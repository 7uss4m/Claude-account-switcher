# Switch between Claude Code accounts without losing any account's credentials.
#
# Windows port of bin/claude-account. Same store layout, same flags, same exit
# codes, same --json shapes -- the two implementations are interchangeable, and
# tests/claude-account.test.sh drives either one.
#
# A login lives in exactly two places, on Windows as on Linux:
#   %USERPROFILE%\.claude\.credentials.json      OAuth access + refresh tokens
#   %USERPROFILE%\.claude.json  -> userID, oauthAccount    cached identity
#
# macOS is deliberately absent: credentials live in the Keychain there, so the
# file-swap this tool is built on does not apply.
#
# Targets Windows PowerShell 5.1, which ships with every supported Windows --
# hence no ternaries, no ??, no -AsHashtable, and no $IsWindows. The non-Windows
# branches exist so the suite can drive this script under pwsh on Linux; see
# docs/design.md.
#
# Spec: docs/design.md
# Tests: tests/claude-account.test.sh (shared with the bash implementation)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$PROG = 'claude-account'

# Distinct exit codes for the two blockable guards, so wrappers (the tray) can
# tell them apart without parsing messages.
$EX_RUNNING = 10
$EX_UNSAVED = 11

# $IsWindows is PowerShell 6+. On 5.1 it is undefined, and 5.1 is Windows-only.
$OnWindows = $true
if (Test-Path Variable:IsWindows) { $OnWindows = $IsWindows }

if ($env:CCA_CONFIG_DIR) { $CFG_DIR = $env:CCA_CONFIG_DIR }
else { $CFG_DIR = Join-Path $HOME '.claude' }
if ($env:CCA_IDENTITY_FILE) { $IDENTITY = $env:CCA_IDENTITY_FILE }
else { $IDENTITY = Join-Path $HOME '.claude.json' }
$CREDS = Join-Path $CFG_DIR '.credentials.json'
$STORE = Join-Path $CFG_DIR 'auth-profiles'

# ------------------------------------------------------------------- output --

# Bypass PowerShell's streams: Write-Error decorates, Write-Host cannot be
# redirected, and both mangle the single-line messages the tests match on.
function Out-Line { param([string]$Text) [Console]::Out.WriteLine($Text) }
function Err-Line { param([string]$Text) [Console]::Error.WriteLine($Text) }

function Die {
    param([string]$Message)
    Err-Line ('{0}: {1}' -f $PROG, $Message)
    exit 1
}

function Show-Usage {
    Out-Line @"
$PROG - switch Claude Code accounts, keeping every account's credentials.

usage:
  $PROG save <name> [--force]     snapshot the logged-in account as <name>
  $PROG list [--json]             list profiles ('*' marks the active one)
  $PROG current [--json]          show the active account
  $PROG use <name> [flags]        switch to <name>
  $PROG rm <name> [--yes]         delete a profile
  $PROG sessions [--json]         PIDs of running Claude Code processes
  $PROG sessions --diagnose       show how every claude process was classified

exit codes:
  0   success
  1   error
  $EX_RUNNING  blocked: Claude Code is running
  $EX_UNSAVED  blocked: the active account has no profile

use flags:
  --force-running    switch even while Claude Code is running
  --force-unsaved    switch even though the active account has no profile
                     (its credentials are discarded - you will have to /login again)
  --force            both of the above
  --dry-run          print what would happen, change nothing

notes:
  Restart Claude Code after a switch; a running session already holds its
  credentials and is unaffected.
  This tool never runs /logout, so no snapshot is invalidated server-side.
  The install locations guard 2 matches are unverified on real Windows installs;
  run '$PROG sessions --diagnose' to confirm the guard sees your sessions.

env:
  CCA_CONFIG_DIR     default `$HOME\.claude
  CCA_IDENTITY_FILE  default `$HOME\.claude.json
"@
}

# ------------------------------------------------------------------ helpers --

# Restrict a path to its owner, SYSTEM and Administrators -- the Windows
# equivalent of the mode 700/600 the Linux implementation sets. Well-known SIDs
# rather than names, because group names are localized.
function Protect-Path {
    param([string]$Path, [switch]$Directory)

    if (-not $OnWindows) {
        $mode = '600'
        if ($Directory) { $mode = '700' }
        & chmod $mode $Path
        return
    }

    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $grants = @("*${me}:(F)", '*S-1-5-18:(F)', '*S-1-5-32-544:(F)')
    if ($Directory) {
        $grants = @("*${me}:(OI)(CI)(F)", '*S-1-5-18:(OI)(CI)(F)', '*S-1-5-32-544:(OI)(CI)(F)')
    }
    # icacls is the one consumer here that rejects forward slashes, and paths
    # arrive that way whenever CCA_CONFIG_DIR came from a shell that uses them.
    $target = $Path.Replace('/', '\')
    $out = & icacls $target /inheritance:r /grant:r @grants 2>&1
    if ($LASTEXITCODE -ne 0) { Die ("could not restrict permissions on {0}: {1}" -f $target, ($out -join ' ')) }
}

# JSON text for an object, refusing to write anything ConvertTo-Json truncated.
#
# ConvertTo-Json defaults to -Depth 2, and past that depth it does not stringify
# a value, it replaces it with "". ~/.claude.json holds project history and MCP
# config nested well past 2, so a naive round-trip is silent data loss. -Depth
# 100 covers real files and the warning check makes the guarantee explicit
# rather than assumed.
function ConvertTo-SafeJson {
    param($Object)
    $warnings = $null
    $json = $Object | ConvertTo-Json -Depth 100 -WarningVariable warnings -WarningAction SilentlyContinue
    if ($warnings) {
        Die "refusing to write: the JSON is nested deeper than 100 levels and would be truncated"
    }
    # LF, so a profile written on Windows is byte-identical to one written on Linux.
    return ($json -replace "`r`n", "`n")
}

# Write text to $Path atomically at owner-only permissions.
#
# Temp file in the same directory, permissions set before the content is
# visible at its final name, then an atomic replace: a crash leaves the
# previous file intact. UTF-8 with no BOM -- Set-Content -Encoding UTF8 on 5.1
# emits one, and a BOM makes the file unreadable to strict JSON parsers.
function Write-FileAtomic {
    param([string]$Path, [string]$Text)

    $tmp = '{0}.tmp.{1}' -f $Path, $PID
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
        Protect-Path $tmp
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            [System.IO.File]::Replace($tmp, $Path, [NullString]::Value)
        }
        else {
            [System.IO.File]::Move($tmp, $Path)
        }
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Copy-FileAtomic {
    param([string]$From, [string]$To)
    Write-FileAtomic -Path $To -Text ([System.IO.File]::ReadAllText($From))
}

function Read-JsonFile {
    param([string]$Path)
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { return $null }
}

function Test-ValidName {
    param([string]$Name)
    if ($Name -eq '.' -or $Name -eq '..') { return $false }
    return ($Name -match '^[A-Za-z0-9._-]+$')
}

function Assert-Name {
    param([string]$Name)
    if (-not $Name) { Die 'missing profile name (see -h)' }
    if (-not (Test-ValidName $Name)) {
        Die ("invalid profile name '{0}' (allowed: letters, digits, . _ -)" -f $Name)
    }
}

function Get-ProfileDir {
    param([string]$Name)
    return (Join-Path $STORE $Name)
}

function Assert-Profile {
    param([string]$Name)
    $d = Get-ProfileDir $Name
    if (-not (Test-Path -LiteralPath $d -PathType Container)) { Die ("no such profile: {0}" -f $Name) }
    if (-not ((Test-Path -LiteralPath (Join-Path $d 'credentials.json')) -and
              (Test-Path -LiteralPath (Join-Path $d 'identity.json')))) {
        Die ("profile '{0}' is incomplete (missing credentials.json or identity.json)" -f $Name)
    }
}

# A nested field of a parsed object, or '' when any step is absent. Mirrors
# jq's '// empty' so the --json surface matches the bash implementation, which
# emits "" rather than null for a missing field.
function Get-Field {
    param($Object, [string]$Path)
    $node = $Object
    foreach ($part in $Path.Split('.')) {
        if ($null -eq $node) { return '' }
        if (-not ($node.PSObject.Properties.Name -contains $part)) { return '' }
        $node = $node.$part
    }
    if ($null -eq $node) { return '' }
    return [string]$node
}

function Get-Identity { return (Read-JsonFile $IDENTITY) }

# True when a credentials file holds a token that can actually be used.
#
# When a refresh fails, Claude Code rewrites the live credentials with
# accessToken and refreshToken emptied and expiresAt zeroed, leaving scopes,
# subscriptionType and refreshTokenExpiresAt in place. The file still exists and
# still parses, so "it exists" is not a sufficient check: copying that state over
# a working profile destroys it.
function Test-UsableToken {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $o = Read-JsonFile $Path
    if ($null -eq $o) { return $false }
    if ($o.PSObject.Properties.Name -contains 'claudeAiOauth') { $o = $o.claudeAiOauth }
    if ($null -eq $o) { return $false }
    return (((Get-Field $o 'accessToken').Length -gt 0) -and
            ((Get-Field $o 'refreshToken').Length -gt 0))
}

# Copy the live credentials into a profile, keeping one previous generation
# beside it. There is no other copy of a profile's tokens anywhere, so an
# overwrite that turns out to be wrong is otherwise unrecoverable.
function Copy-CredentialSnapshot {
    param([string]$Dest)
    if (Test-Path -LiteralPath $Dest -PathType Leaf) {
        Copy-FileAtomic -From $Dest -To ($Dest -replace '\.json$', '.prev.json')
    }
    Copy-FileAtomic -From $CREDS -To $Dest
}

function Get-ActiveUuid {
    return (Get-Field (Get-Identity) 'oauthAccount.accountUuid')
}

function Get-ProfileNames {
    if (-not (Test-Path -LiteralPath $STORE -PathType Container)) { return @() }
    $names = @()
    foreach ($d in (Get-ChildItem -LiteralPath $STORE -Directory -ErrorAction SilentlyContinue)) {
        if (Test-Path -LiteralPath (Join-Path $d.FullName 'identity.json')) { $names += $d.Name }
    }
    return ($names | Sort-Object)
}

function Get-ProfileField {
    param([string]$Name, [string]$Path)
    return (Get-Field (Read-JsonFile (Join-Path (Get-ProfileDir $Name) 'identity.json')) $Path)
}

function Get-ActiveProfile {
    param([string]$Uuid)
    if (-not $Uuid) { return '' }
    foreach ($name in (Get-ProfileNames)) {
        if ((Get-ProfileField $name 'oauthAccount.accountUuid') -eq $Uuid) { return $name }
    }
    return ''
}

# Executable paths that mean "this is the Claude Code CLI", and paths that look
# like it but are not.
#
# UNVERIFIED on real Windows installs -- the Linux patterns were measured, these
# are inferred from the documented install locations. An unrecognized path
# degrades to "no CLI running", i.e. guard 2 silently passes, so
# 'sessions --diagnose' exists to let a user check the guard rather than trust
# it. The Desktop app matters more here than on Linux: its binary is also
# claude.exe, so only the path distinguishes them.
$CLI_PATTERNS = @(
    '\.local\share\claude\versions\',                       # native installer
    '\microsoft\winget\packages\anthropic.claudecode',      # winget
    '\node_modules\@anthropic-ai\claude-code\',             # npm -g
    'anthropic.claude-code'                                 # VS Code extension
)
$CLI_EXCLUDES = @(
    '\anthropicclaude\',                                    # Claude Desktop
    'claude-desktop'
)

function Test-CliPath {
    param([string]$Path)
    $p = $Path.ToLowerInvariant()
    foreach ($x in $CLI_EXCLUDES) { if ($p.Contains($x)) { return $false } }
    foreach ($m in $CLI_PATTERNS) { if ($p.Contains($m)) { return $true } }
    return $false
}

# PIDs of running Claude Code CLI processes.
#
# Win32_Process.ExecutablePath is the Windows counterpart of /proc/<pid>/exe:
# tasklist reports only image names, and the name is useless here because the
# native installer names its binary after the version while the Desktop app is
# also called claude.exe. Own PID is skipped for the same reason the Linux
# implementation reads /proc rather than matching command lines -- a check for
# "is claude running" that matches itself is always true.
function Get-CliPids {
    if (-not $OnWindows) {
        # Mirrors the bash implementation, so the suite can drive this script
        # under pwsh on Linux.
        $pids = @()
        foreach ($link in (Get-ChildItem '/proc' -Directory -ErrorAction SilentlyContinue)) {
            if ($link.Name -notmatch '^\d+$') { continue }
            if ([int]$link.Name -eq $PID) { continue }
            $target = ''
            try { $target = (Get-Item (Join-Path $link.FullName 'exe') -Force -ErrorAction Stop).Target }
            catch { continue }
            if (-not $target) { continue }
            if ($target -like '*.local/share/claude/versions/*' -or
                $target -match 'anthropic\.claude-code[^/]*/resources/native-binary/claude$') {
                if ($target -notlike '*claude-desktop*') { $pids += [int]$link.Name }
            }
        }
        return $pids
    }

    $pids = @()
    foreach ($p in (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
        if (-not $p.ExecutablePath) { continue }
        if ($p.ProcessId -eq $PID) { continue }
        if (Test-CliPath $p.ExecutablePath) { $pids += [int]$p.ProcessId }
    }
    return $pids
}

function Get-ActiveDescription {
    $id = Get-Identity
    $email = Get-Field $id 'oauthAccount.emailAddress'
    $org = Get-Field $id 'oauthAccount.organizationName'
    if (-not $email) { return 'unknown account' }
    if ($org) { return ('{0} ({1})' -f $email, $org) }
    return $email
}

function Invoke-Preflight {
    if (-not (Test-Path -LiteralPath $IDENTITY -PathType Leaf)) {
        Die ("identity file not found: {0}" -f $IDENTITY)
    }
    if ($null -eq (Read-JsonFile $IDENTITY)) {
        Die ("identity file is not valid JSON: {0}" -f $IDENTITY)
    }
}

# Write {userID, oauthAccount} of the live identity to a profile.
function Save-IdentitySnapshot {
    param([string]$Dest)
    $id = Get-Identity
    $snap = New-Object PSObject
    foreach ($key in @('userID', 'oauthAccount')) {
        $value = $null
        if ($id.PSObject.Properties.Name -contains $key) { $value = $id.$key }
        Add-Member -InputObject $snap -MemberType NoteProperty -Name $key -Value $value
    }
    Write-FileAtomic -Path $Dest -Text ((ConvertTo-SafeJson $snap) + "`n")
}

# The new contents of the identity file: userID + oauthAccount from a profile,
# every other key untouched.
#
# Returns the text rather than writing it, so a caller can validate the whole
# switch before touching anything. The whole file is reparsed and rewritten, so
# it is checked first: every other top-level key must still hold the same value.
# That file holds project history and MCP config, and this is the one operation
# in the tool that could destroy them.
function Get-IdentityTextFromProfile {
    param([string]$Name)

    $orig = Get-Identity
    $snap = Read-JsonFile (Join-Path (Get-ProfileDir $Name) 'identity.json')
    if ($null -eq $snap) { Die ("profile '{0}' has an unreadable identity.json" -f $Name) }

    $updated = Read-JsonFile $IDENTITY
    foreach ($key in $snap.PSObject.Properties.Name) {
        if ($updated.PSObject.Properties.Name -contains $key) { $updated.$key = $snap.$key }
        else { Add-Member -InputObject $updated -MemberType NoteProperty -Name $key -Value $snap.$key }
    }

    $text = (ConvertTo-SafeJson $updated) + "`n"
    $check = $text | ConvertFrom-Json
    $preserved = @($orig.PSObject.Properties.Name | Where-Object { $snap.PSObject.Properties.Name -notcontains $_ })
    foreach ($key in $preserved) {
        if ($check.PSObject.Properties.Name -notcontains $key) {
            Die ("aborted: rewriting {0} would drop the key '{1}' -- nothing was changed" -f $IDENTITY, $key)
        }
        $before = ConvertTo-SafeJson $orig.$key
        $after = ConvertTo-SafeJson $check.$key
        if ($before -ne $after) {
            Die ("aborted: rewriting {0} would alter the key '{1}' -- nothing was changed" -f $IDENTITY, $key)
        }
    }

    return $text
}

# ----------------------------------------------------------------- commands --

function Invoke-Save {
    param([string[]]$Argv)
    $name = ''
    $force = $false
    foreach ($a in $Argv) {
        switch ($a) {
            '--force' { $force = $true }
            default {
                if ($a.StartsWith('-')) { Die ("unknown flag for save: {0}" -f $a) }
                if (-not $name) { $name = $a } else { Die ("unexpected argument: {0}" -f $a) }
            }
        }
    }
    Assert-Name $name

    if (-not (Test-Path -LiteralPath $CREDS -PathType Leaf)) {
        Die ("no credentials file at {0} - you are logged out; run claude and /login first" -f $CREDS)
    }
    if (-not (Test-UsableToken $CREDS)) {
        Die ("the live credentials at {0} hold no usable token - Claude Code is logged out, or its session expired and could not be refreshed. Run claude and /login first; saving now would store an empty token." -f $CREDS)
    }
    if (-not (Get-ActiveUuid)) {
        Die ("no oauthAccount in {0} - cannot identify the logged-in account" -f $IDENTITY)
    }

    $d = Get-ProfileDir $name
    if ((Test-Path -LiteralPath $d -PathType Container) -and (-not $force)) {
        Die ("profile '{0}' already exists - pass --force to overwrite it" -f $name)
    }

    if (-not (Test-Path -LiteralPath $STORE -PathType Container)) {
        New-Item -ItemType Directory -Path $STORE -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $d -PathType Container)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }
    Protect-Path $STORE -Directory
    Protect-Path $d -Directory

    Copy-CredentialSnapshot -Dest (Join-Path $d 'credentials.json')
    Save-IdentitySnapshot -Dest (Join-Path $d 'identity.json')

    Out-Line ("saved '{0}' - {1}" -f $name, (Get-ActiveDescription))
}

function Invoke-List {
    param([string[]]$Argv)
    $json = $false
    foreach ($a in $Argv) {
        if ($a -eq '--json') { $json = $true } else { Die ("unknown flag for list: {0}" -f $a) }
    }

    $uuid = Get-ActiveUuid
    $cur = Get-ActiveProfile $uuid
    $names = Get-ProfileNames

    if ($json) {
        $profiles = @()
        foreach ($name in $names) {
            $profiles += [PSCustomObject]@{
                name   = $name
                email  = (Get-ProfileField $name 'oauthAccount.emailAddress')
                org    = (Get-ProfileField $name 'oauthAccount.organizationName')
                uuid   = (Get-ProfileField $name 'oauthAccount.accountUuid')
                active = ($name -eq $cur -and $cur -ne '')
                usable = [bool](Test-UsableToken (Join-Path (Get-ProfileDir $name) 'credentials.json'))
            }
        }
        $active = $null
        if ($cur) { $active = $cur }
        Out-Line (ConvertTo-SafeJson ([PSCustomObject]@{ active = $active; profiles = @($profiles) }))
        return
    }

    foreach ($name in $names) {
        $mark = ' '
        if ($name -eq $cur -and $cur -ne '') { $mark = '*' }
        $email = Get-ProfileField $name 'oauthAccount.emailAddress'
        if (-not $email) { $email = '?' }
        $org = Get-ProfileField $name 'oauthAccount.organizationName'
        $note = ''
        if (-not (Test-UsableToken (Join-Path (Get-ProfileDir $name) 'credentials.json'))) {
            $note = '  (no token - re-save it)'
        }
        Out-Line ('{0} {1,-14} {2,-34} {3}{4}' -f $mark, $name, $email, $org, $note)
    }
    if ($names.Count -eq 0) { Out-Line ("no profiles yet - run: {0} save <name>" -f $PROG) }

    if ($uuid -and (-not $cur)) {
        Out-Line ''
        Out-Line ('active account is unsaved: {0}' -f (Get-ActiveDescription))
    }
}

function Invoke-Current {
    param([string[]]$Argv)
    $json = $false
    foreach ($a in $Argv) {
        if ($a -eq '--json') { $json = $true } else { Die ("unknown flag for current: {0}" -f $a) }
    }

    $id = Get-Identity
    $uuid = Get-ActiveUuid
    $cur = Get-ActiveProfile $uuid

    if ($json) {
        $loggedOut = (-not (Test-Path -LiteralPath $CREDS -PathType Leaf)) -or (-not $uuid)
        $profile = $null
        if ($cur) { $profile = $cur }
        Out-Line (ConvertTo-SafeJson ([PSCustomObject]@{
            logged_out = [bool]$loggedOut
            usable     = [bool](Test-UsableToken $CREDS)
            email      = (Get-Field $id 'oauthAccount.emailAddress')
            org        = (Get-Field $id 'oauthAccount.organizationName')
            uuid       = $uuid
            profile    = $profile
        }))
        return
    }

    if (-not (Test-Path -LiteralPath $CREDS -PathType Leaf)) {
        Out-Line ('logged out - no credentials file at {0}' -f $CREDS)
        return
    }
    if (-not $uuid) {
        Out-Line ('logged out - no oauthAccount in {0}' -f $IDENTITY)
        return
    }
    if (-not (Test-UsableToken $CREDS)) {
        Out-Line ('session expired - {0} is still the cached account, but its tokens were cleared' -f (Get-ActiveDescription))
        Out-Line ('run claude and /login again, then: {0} save <name> --force' -f $PROG)
        return
    }
    if ($cur) {
        Out-Line ("{0} - profile '{1}'" -f (Get-ActiveDescription), $cur)
    }
    else {
        Out-Line ('{0} - unsaved (no profile matches; run: {1} save <name>)' -f (Get-ActiveDescription), $PROG)
    }
}

function Invoke-Use {
    param([string[]]$Argv)
    $name = ''
    $forceRunning = $false
    $forceUnsaved = $false
    $dry = $false
    foreach ($a in $Argv) {
        switch ($a) {
            '--force' { $forceRunning = $true; $forceUnsaved = $true }
            '--force-running' { $forceRunning = $true }
            '--force-unsaved' { $forceUnsaved = $true }
            '--dry-run' { $dry = $true }
            default {
                if ($a.StartsWith('-')) { Die ("unknown flag for use: {0}" -f $a) }
                if (-not $name) { $name = $a } else { Die ("unexpected argument: {0}" -f $a) }
            }
        }
    }
    Assert-Name $name
    Assert-Profile $name
    if (-not (Test-UsableToken (Join-Path (Get-ProfileDir $name) 'credentials.json'))) {
        Die ("profile '{0}' holds no usable token - it was saved while logged out, or blanked by a failed refresh. Restoring it would leave you logged out. Run claude, /login as that account, then: {1} save {0} --force" -f $name, $PROG)
    }

    $uuid = Get-ActiveUuid
    $cur = Get-ActiveProfile $uuid
    $targetUuid = Get-ProfileField $name 'oauthAccount.accountUuid'

    if ($uuid -and $uuid -eq $targetUuid) {
        Out-Line ("'{0}' is already the active account - nothing to do" -f $name)
        return
    }

    # Guard 2: a running CLI rewrites the identity file on exit, clobbering the swap.
    $pids = @(Get-CliPids)
    if ($pids.Count -gt 0 -and (-not $forceRunning)) {
        Err-Line ('{0}: Claude Code is running ({1} process(es): {2}).' -f $PROG, $pids.Count, ($pids -join ' '))
        Err-Line ('       It rewrites {0} on exit, which would undo this switch.' -f $IDENTITY)
        Err-Line '       Quit every session - IDE/VS Code extension sessions count too -'
        Err-Line '       or pass --force-running.'
        exit $EX_RUNNING
    }

    # Guard 3: never silently discard a login that has no snapshot.
    if ($uuid -and (-not $cur) -and (-not $forceUnsaved)) {
        Err-Line ('{0}: the active account has no profile: {1}' -f $PROG, (Get-ActiveDescription))
        Err-Line ("       Switching would discard its credentials. Run '{0} save <name>' first," -f $PROG)
        Err-Line '       or pass --force-unsaved to abandon them.'
        exit $EX_UNSAVED
    }

    if ($dry) {
        Out-Line ('dry run - nothing changed ({0} CLI process(es) detected)' -f $pids.Count)
        if ($cur) {
            if (Test-UsableToken $CREDS) {
                Out-Line ("  refresh snapshot of '{0}' from the live files" -f $cur)
            }
            else {
                Out-Line ("  leave profile '{0}' unchanged (live credentials hold no usable token)" -f $cur)
            }
        }
        Out-Line ('  {0} -> {1}' -f (Join-Path (Get-ProfileDir $name) 'credentials.json'), $CREDS)
        Out-Line ('  set userID + oauthAccount in {0} from {1}' -f $IDENTITY, (Join-Path (Get-ProfileDir $name) 'identity.json'))
        return
    }

    # Build and validate the new identity file before a single byte is written.
    # Refusing after the credentials were already swapped would leave one
    # account's tokens beside the other's identity -- worse than not switching.
    $identityText = Get-IdentityTextFromProfile -Name $name

    # Refresh the outgoing profile: Claude Code rotates the refresh token as you
    # use it, so a snapshot taken at `save` time goes stale.
    #
    # Unless the live credentials have been blanked by a failed refresh, in which
    # case the snapshot is skipped entirely: switching away from a dead session is
    # exactly when you need it to work, and must not cost you the profile.
    $snapped = $false
    if ($cur) {
        if (Test-UsableToken $CREDS) {
            Copy-CredentialSnapshot -Dest (Join-Path (Get-ProfileDir $cur) 'credentials.json')
            Save-IdentitySnapshot -Dest (Join-Path (Get-ProfileDir $cur) 'identity.json')
            $snapped = $true
        }
        else {
            Err-Line ("{0}: the live credentials hold no usable token, so profile '{1}' was left unchanged." -f $PROG, $cur)
            Err-Line '       Its stored token is whatever was last saved; re-save it after you /login again.'
        }
    }

    Copy-FileAtomic -From (Join-Path (Get-ProfileDir $name) 'credentials.json') -To $CREDS
    Write-FileAtomic -Path $IDENTITY -Text $identityText

    $id = Get-Identity
    $email = Get-Field $id 'oauthAccount.emailAddress'
    if (-not $email) { $email = 'unknown' }
    $org = Get-Field $id 'oauthAccount.organizationName'
    if ($snapped) { Out-Line ("refreshed snapshot of '{0}'" -f $cur) }
    $suffix = ''
    if ($org) { $suffix = ' ({0})' -f $org }
    Out-Line ("now '{0}' - {1}{2}" -f $name, $email, $suffix)
    Out-Line 'restart Claude Code to pick this up.'
}

function Invoke-Sessions {
    param([string[]]$Argv)
    $json = $false
    $diagnose = $false
    foreach ($a in $Argv) {
        switch ($a) {
            '--json' { $json = $true }
            '--diagnose' { $diagnose = $true }
            default { Die ("unknown flag for sessions: {0}" -f $a) }
        }
    }

    if ($diagnose) {
        Invoke-SessionsDiagnose
        return
    }

    $pids = @(Get-CliPids)
    if ($json) {
        Out-Line (ConvertTo-SafeJson ([PSCustomObject]@{ count = $pids.Count; pids = @($pids) }))
        return
    }
    foreach ($p in $pids) { Out-Line ([string]$p) }
}

# Guard 2 matches install paths that were never measured on a real Windows
# install, and an unrecognized path makes the guard silently pass. This prints
# the evidence so a user can see whether their sessions are actually detected.
function Invoke-SessionsDiagnose {
    if (-not $OnWindows) {
        Out-Line 'sessions --diagnose is Windows-only (the Linux guard reads /proc).'
        return
    }

    Out-Line 'processes whose executable path mentions claude:'
    $any = $false
    foreach ($p in (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
        if (-not $p.ExecutablePath) { continue }
        if (-not $p.ExecutablePath.ToLowerInvariant().Contains('claude')) { continue }
        $any = $true
        $verdict = 'ignored  (no pattern matched)'
        $low = $p.ExecutablePath.ToLowerInvariant()
        foreach ($x in $CLI_EXCLUDES) {
            if ($low.Contains($x)) { $verdict = ('excluded (matched "{0}")' -f $x); break }
        }
        if ($verdict -like 'ignored*') {
            foreach ($m in $CLI_PATTERNS) {
                if ($low.Contains($m)) { $verdict = ('COUNTED  (matched "{0}")' -f $m); break }
            }
        }
        if ($p.ProcessId -eq $PID) { $verdict = 'skipped  (this process)' }
        Out-Line ('  {0,-7} {1}' -f $p.ProcessId, $verdict)
        Out-Line ('          {0}' -f $p.ExecutablePath)
    }
    if (-not $any) { Out-Line '  (none)' }
    Out-Line ''
    Out-Line ('guard 2 counts {0} session(s).' -f @(Get-CliPids).Count)
    Out-Line 'If a real Claude Code session is running and is not COUNTED, guard 2 will not'
    Out-Line 'protect you: report the path above so the pattern list can be corrected.'
}

function Invoke-Remove {
    param([string[]]$Argv)
    $name = ''
    $yes = $false
    foreach ($a in $Argv) {
        switch ($a) {
            '--yes' { $yes = $true }
            '-y' { $yes = $true }
            default {
                if ($a.StartsWith('-')) { Die ("unknown flag for rm: {0}" -f $a) }
                if (-not $name) { $name = $a } else { Die ("unexpected argument: {0}" -f $a) }
            }
        }
    }
    Assert-Name $name
    Assert-Profile $name

    if (-not $yes) {
        [Console]::Out.Write(("delete profile '{0}' ({1})? its credentials cannot be recovered [y/N] " -f `
            $name, (Get-ProfileField $name 'oauthAccount.emailAddress')))
        $reply = [Console]::In.ReadLine()
        if ($reply -notmatch '^[yY]([eE][sS])?$') { Out-Line 'aborted'; return }
    }

    Remove-Item -LiteralPath (Get-ProfileDir $name) -Recurse -Force
    Out-Line ("deleted '{0}'" -f $name)
}

# --------------------------------------------------------------------- main --

$argv = @($args)
if ($argv.Count -eq 0) { Show-Usage; exit 1 }

if ($argv[0] -eq '-h' -or $argv[0] -eq '--help' -or $argv[0] -eq 'help') { Show-Usage; exit 0 }

Invoke-Preflight
$sub = $argv[0]
$rest = @()
if ($argv.Count -gt 1) { $rest = $argv[1..($argv.Count - 1)] }

switch ($sub) {
    'save' { Invoke-Save $rest }
    'list' { Invoke-List $rest }
    'ls' { Invoke-List $rest }
    'current' { Invoke-Current $rest }
    'use' { Invoke-Use $rest }
    'rm' { Invoke-Remove $rest }
    'sessions' { Invoke-Sessions $rest }
    default { Die ("unknown command '{0}' (see -h)" -f $sub) }
}
exit 0
