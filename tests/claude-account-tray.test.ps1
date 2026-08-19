# Headless flow tests for bin/claude-account-tray.ps1
#
# Exercises Resolve-Switch against a stubbed claude-account CLI and a scripted
# Ui, so every guard negotiation is verified without a display, a tray, WinForms,
# or real credentials. The stub records the exact argv of each call, which is
# what we assert on: the point is that nothing mutates until all guards are
# satisfied.
#
# The same thirteen scenarios as tests/claude-account-tray.test.py, so the two
# trays are known to negotiate the guards identically.
#
# Set TRAY to test an installed copy instead of this repo's.

$ErrorActionPreference = 'Stop'

$HERE = Split-Path -Parent $MyInvocation.MyCommand.Path
$TRAY = $env:TRAY
if (-not $TRAY) { $TRAY = Join-Path $HERE '..\bin\claude-account-tray.ps1' }

$script:PASS = 0
$script:FAIL = 0

function Write-Ok {
    param([string]$Name)
    $script:PASS++
    [Console]::Out.WriteLine(("  {0}ok{1}   {2}" -f "$([char]27)[32m", "$([char]27)[0m", $Name))
}

function Write-Bad {
    param([string]$Name, [string]$Detail = '')
    $script:FAIL++
    [Console]::Out.WriteLine(("  {0}FAIL{1} {2}" -f "$([char]27)[31m", "$([char]27)[0m", $Name))
    if ($Detail) { [Console]::Out.WriteLine('       ' + $Detail) }
}

function Check {
    param([string]$Name, $Got, $Want)
    $g = ($Got | ForEach-Object { "$_" }) -join ' | '
    $w = ($Want | ForEach-Object { "$_" }) -join ' | '
    if ($g -eq $w) { Write-Ok $Name } else { Write-Bad $Name ("expected [{0}] got [{1}]" -f $w, $g) }
}

# A fake claude-account on disk. Pops one queued response per invocation.
function New-Stub {
    param([string]$Dir, $Responses)

    $stub = [PSCustomObject]@{
        Log  = (Join-Path $Dir 'calls.log')
        Plan = (Join-Path $Dir 'plan.json')
        Path = (Join-Path $Dir 'claude-account.ps1')
    }
    ConvertTo-Json @($Responses) -Depth 10 | Set-Content -LiteralPath $stub.Plan -Encoding utf8

    $body = @'
$log = '__LOG__'
$plan = '__PLAN__'
Add-Content -LiteralPath $log -Value (($args -join ' ').Trim())
$q = @(Get-Content -Raw -LiteralPath $plan | ConvertFrom-Json)
$counter = "$plan.n"
$n = 0
if (Test-Path -LiteralPath $counter) { $n = [int](Get-Content -Raw -LiteralPath $counter) }
Set-Content -LiteralPath $counter -Value ([string]($n + 1))
if ($n -ge $q.Count) { [Console]::Error.WriteLine('stub: unexpected extra call'); exit 99 }
$r = $q[$n]
if ($r.out) { [Console]::Out.Write([string]$r.out) }
if ($r.err) { [Console]::Error.Write([string]$r.err) }
exit ([int]$r.rc)
'@
    $body = $body.Replace('__LOG__', $stub.Log).Replace('__PLAN__', $stub.Plan)
    Set-Content -LiteralPath $stub.Path -Value $body -Encoding utf8

    Add-Member -InputObject $stub -MemberType ScriptMethod -Name Calls -Value {
        if (-not (Test-Path -LiteralPath $this.Log)) { return @() }
        return @(Get-Content -LiteralPath $this.Log | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() })
    }
    return $stub
}

# Scripted answers; records which dialogs were shown.
function New-FakeUi {
    param($Running = $true, [string]$Unsaved = 'cancel', $ProfileName = 'newprof')

    $ui = [PSCustomObject]@{
        AnswerRunning = [bool]$Running
        AnswerUnsaved = $Unsaved
        AnswerName    = $ProfileName
        Shown         = @()
        Errors        = @()
        Notices       = @()
    }
    Add-Member -InputObject $ui -MemberType ScriptMethod -Name ConfirmRunning -Value {
        param([int]$Count, $Pids)
        $this.Shown += ('running({0})' -f $Count)
        return $this.AnswerRunning
    }
    Add-Member -InputObject $ui -MemberType ScriptMethod -Name AskUnsaved -Value {
        param([string]$Email)
        $this.Shown += ('unsaved({0})' -f $Email)
        return $this.AnswerUnsaved
    }
    Add-Member -InputObject $ui -MemberType ScriptMethod -Name PromptName -Value {
        $this.Shown += 'prompt_name'
        return $this.AnswerName
    }
    Add-Member -InputObject $ui -MemberType ScriptMethod -Name ShowError -Value {
        param([string]$Message)
        $this.Errors += $Message
    }
    Add-Member -InputObject $ui -MemberType ScriptMethod -Name Notify -Value {
        param([string]$Title, [string]$Body = '')
        $this.Notices += $Title
    }
    return $ui
}

function Resp {
    param([int]$Rc = 0, [string]$Out = '', [string]$Err = '')
    return [PSCustomObject]@{ rc = $Rc; out = $Out; err = $Err }
}

$SESSIONS = '{"count":3,"pids":[111,222,333]}'
$CURRENT_UNSAVED = '{"logged_out":false,"email":"x@y.com","org":"Y","uuid":"u","profile":null}'

function Invoke-Scenario {
    param([string]$Name, $Responses, $Ui, [string[]]$ExpectCalls, [bool]$ExpectResult, $ExpectShown)

    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('cca-tray.' + [System.IO.Path]::GetRandomFileName())
    $null = New-Item -ItemType Directory -Path $dir -Force
    try {
        $stub = New-Stub -Dir $dir -Responses $Responses
        $cli = New-Cli -Path $stub.Path
        $result = Resolve-Switch $cli 'work' $Ui

        [Console]::Out.WriteLine('')
        [Console]::Out.WriteLine($Name)
        Check '  result' $result $ExpectResult
        Check '  call sequence' $stub.Calls() $ExpectCalls
        if ($null -ne $ExpectShown) { Check '  dialogs shown' $Ui.Shown $ExpectShown }
        return $Ui
    }
    finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
}

# ------------------------------------------------------------------ tests ----

. $TRAY

[Console]::Out.WriteLine('module loads headlessly')
Write-Ok 'dot-sourced without a display or WinForms'
Check 'EX_RUNNING' $EX_RUNNING 10
Check 'EX_UNSAVED' $EX_UNSAVED 11

# Clean path: dry-run passes, real switch runs. Exactly two calls, no dialogs.
$null = Invoke-Scenario 'clean switch' `
    @((Resp 0 'dry run'), (Resp 0 'now work')) `
    (New-FakeUi) `
    @('use work --dry-run', 'use work') $true @()

# Guard 2 confirmed: probe, sessions lookup, re-probe with force, then the real switch.
$null = Invoke-Scenario 'guard 2 -> switch anyway' `
    @((Resp 10 '' 'running'), (Resp 0 $SESSIONS), (Resp 0 'dry run'), (Resp 0 'now work')) `
    (New-FakeUi -Running $true) `
    @('use work --dry-run', 'sessions --json', 'use work --force-running --dry-run', 'use work --force-running') `
    $true @('running(3)')

# Guard 2 declined: nothing mutates -- no bare `use` ever runs.
$ui = Invoke-Scenario 'guard 2 -> cancel' `
    @((Resp 10 '' 'running'), (Resp 0 $SESSIONS)) `
    (New-FakeUi -Running $false) `
    @('use work --dry-run', 'sessions --json') $false @('running(3)')
Check '  no error dialog' $ui.Errors @()
Check '  no notification' $ui.Notices @()

# Guard 3, save first: probe, current, save, re-probe (now clean), real switch.
$null = Invoke-Scenario 'guard 3 -> save first' `
    @((Resp 11 '' 'unsaved'), (Resp 0 $CURRENT_UNSAVED), (Resp 0 'saved'), (Resp 0 'dry run'), (Resp 0 'now work')) `
    (New-FakeUi -Unsaved 'save' -ProfileName 'personal') `
    @('use work --dry-run', 'current --json', 'save personal --force', 'use work --dry-run', 'use work') `
    $true @('unsaved(x@y.com)', 'prompt_name')

# Guard 3, discard: forwards --force-unsaved rather than saving anything.
$null = Invoke-Scenario 'guard 3 -> discard' `
    @((Resp 11 '' 'unsaved'), (Resp 0 $CURRENT_UNSAVED), (Resp 0 'dry run'), (Resp 0 'now work')) `
    (New-FakeUi -Unsaved 'discard') `
    @('use work --dry-run', 'current --json', 'use work --force-unsaved --dry-run', 'use work --force-unsaved') `
    $true @('unsaved(x@y.com)')

# Guard 3 cancelled: two probes only.
$null = Invoke-Scenario 'guard 3 -> cancel' `
    @((Resp 11 '' 'unsaved'), (Resp 0 $CURRENT_UNSAVED)) `
    (New-FakeUi -Unsaved 'cancel') `
    @('use work --dry-run', 'current --json') $false $null

# Empty name at the prompt aborts without calling save.
$null = Invoke-Scenario 'guard 3 -> save, name cancelled' `
    @((Resp 11 '' 'unsaved'), (Resp 0 $CURRENT_UNSAVED)) `
    (New-FakeUi -Unsaved 'save' -ProfileName $null) `
    @('use work --dry-run', 'current --json') $false @('unsaved(x@y.com)', 'prompt_name')

# Both guards in sequence: running confirmed, then unsaved discarded.
$null = Invoke-Scenario 'guard 2 then guard 3' `
    @((Resp 10 '' 'running'), (Resp 0 $SESSIONS), (Resp 11 '' 'unsaved'), (Resp 0 $CURRENT_UNSAVED),
      (Resp 0 'dry run'), (Resp 0 'now work')) `
    (New-FakeUi -Running $true -Unsaved 'discard') `
    @('use work --dry-run', 'sessions --json', 'use work --force-running --dry-run', 'current --json',
      'use work --force-running --force-unsaved --dry-run', 'use work --force-running --force-unsaved') `
    $true @('running(3)', 'unsaved(x@y.com)')

# A generic failure surfaces the CLI's stderr and stops.
$ui = Invoke-Scenario 'generic error' `
    @((Resp 1 '' 'no such profile: work')) `
    (New-FakeUi) `
    @('use work --dry-run') $false $null
Check '  error shown' $ui.Errors @('no such profile: work')

# Guards pass but the real switch fails: the error surfaces, no success notice.
$ui = Invoke-Scenario 'real switch fails after clean probe' `
    @((Resp 0 'dry run'), (Resp 1 '' 'disk full')) `
    (New-FakeUi) `
    @('use work --dry-run', 'use work') $false $null
Check '  error shown' $ui.Errors @('disk full')
Check '  no success notice' $ui.Notices @()

# A save that fails during guard-3 negotiation aborts the switch.
$ui = Invoke-Scenario 'save fails during guard 3' `
    @((Resp 11 '' 'unsaved'), (Resp 0 $CURRENT_UNSAVED), (Resp 1 '' 'profile exists')) `
    (New-FakeUi -Unsaved 'save' -ProfileName 'dup') `
    @('use work --dry-run', 'current --json', 'save dup --force') $false $null
Check '  error shown' $ui.Errors @('profile exists')

# A dead profile is marked in the menu, so it is visible before it is clicked.
[Console]::Out.WriteLine('')
[Console]::Out.WriteLine('profile labels')
Check '  healthy profile' `
    (Get-ProfileLabel ([PSCustomObject]@{ name = 'work'; email = 'a@b.c'; usable = $true })) `
    'work   a@b.c'
Check '  blanked profile marked' `
    (Get-ProfileLabel ([PSCustomObject]@{ name = 'abd'; email = 'a@b.c'; usable = $false })) `
    'abd   a@b.c   (no token - re-save)'
Check '  usable defaults to true' `
    (Get-ProfileLabel ([PSCustomObject]@{ name = 'work'; email = 'a@b.c' })) `
    'work   a@b.c'
Check '  missing email omitted' `
    (Get-ProfileLabel ([PSCustomObject]@{ name = 'work'; usable = $true })) `
    'work'

# Selecting a dead profile surfaces the CLI's explanation and mutates nothing.
$ui = Invoke-Scenario 'dead target refused' `
    @((Resp 1 '' "profile 'work' holds no usable token - ... save work --force")) `
    (New-FakeUi) `
    @('use work --dry-run') $false
Check '  explanation reached the user' ($ui.Errors[0] -like '*no usable token*') $true
Check '  no success notice' $ui.Notices.Count 0

# Cli surfaces malformed JSON as CliError rather than crashing the tray.
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('cca-tray.' + [System.IO.Path]::GetRandomFileName())
$null = New-Item -ItemType Directory -Path $dir -Force
[Console]::Out.WriteLine('')
[Console]::Out.WriteLine('malformed JSON')
try {
    $stub = New-Stub -Dir $dir -Responses @((Resp 0 'not json'))
    $null = (New-Cli -Path $stub.Path).Profiles()
    Write-Bad '  raises CliError'
}
catch {
    # Asserted through the tray's own unwrapping helper, not a catch constraint:
    # PowerShell wraps what a ScriptMethod throws, so this is exactly the check
    # the tray's handlers make.
    $m = Get-CliErrorMessage $_
    Check '  raises CliError' ($null -ne $m) $true
    Check '  message mentions JSON' ($m -like '*JSON*') $true
}
finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }

# A missing CLI is an error, not a stack trace.
[Console]::Out.WriteLine('')
[Console]::Out.WriteLine('missing CLI')
try {
    $null = (New-Cli -Path (Join-Path ([System.IO.Path]::GetTempPath()) 'nonexistent-claude-account.ps1')).Current()
    Write-Bad '  raises CliError'
}
catch { Check '  raises CliError' ($null -ne (Get-CliErrorMessage $_)) $true }

[Console]::Out.WriteLine('')
[Console]::Out.WriteLine(('{0} passed, {1} failed' -f $script:PASS, $script:FAIL))
if ($script:FAIL -gt 0) { exit 1 }
exit 0
