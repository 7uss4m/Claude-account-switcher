# System-tray switcher for Claude Code accounts (Windows, WinForms NotifyIcon).
#
# Windows counterpart of bin/claude-account-tray. Owns no credential logic:
# every operation shells out to claude-account.ps1, which answers the same
# contract as the bash CLI and is covered by tests/claude-account.test.sh. This
# file is menu, dialogs, and flow only.
#
# The switch flow lives in Resolve-Switch, a function taking a Cli and a Ui, so
# it can be exercised headlessly with stubs -- see tests/claude-account-tray.test.ps1.
# Nothing here loads WinForms at file scope, so the tests can dot-source this
# file on a machine with no display and no WinForms at all.
#
# Spec: docs/design.md

Set-StrictMode -Version 2.0

$APP_ID = 'claude-account-tray'
$MUTEX_NAME = 'Global\claude-account-tray'

# Exit codes from claude-account: the two guards a wrapper can offer to override.
$EX_RUNNING = 10
$EX_UNSAVED = 11

class CliError : System.Exception {
    CliError([string]$Message) : base($Message) {}
}

# The CliError message behind an error record, or $null if it is something else.
#
# PowerShell wraps anything thrown inside a ScriptMethod in a
# MethodInvocationException, so `catch [CliError]` never fires for the Cli
# methods below -- a failing CLI would take the tray down instead of opening an
# error dialog. Every handler unwraps through this instead, and rethrows what it
# does not recognize rather than swallowing real faults.
function Get-CliErrorMessage {
    param($ErrorRecord)
    $ex = $ErrorRecord.Exception
    while ($ex) {
        if ($ex -is [CliError]) { return $ex.Message }
        $ex = $ex.InnerException
    }
    return $null
}

# StrictMode 2.0 makes a missing property an error, and every field of the CLI's
# --json surface is optional as far as this file is concerned.
function Get-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object.PSObject.Properties.Name -notcontains $Name) { return $null }
    return $Object.$Name
}

function Get-FirstNonEmpty {
    foreach ($v in $args) { if ($v) { return $v } }
    return ''
}

function Find-Cli {
    <#
      Checked in order so a clone runs from its own tree, an installed copy finds
      the installed CLI, and CCA_CLI always wins for tests.
    #>
    if ($env:CCA_CLI) { return $env:CCA_CLI }
    $candidates = @(
        (Join-Path $PSScriptRoot 'claude-account.ps1'),
        (Join-Path $HOME '.claude\bin\claude-account.ps1'),
        (Join-Path $env:LOCALAPPDATA 'Programs\claude-account\claude-account.ps1')
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    $found = Get-Command 'claude-account.ps1' -ErrorAction SilentlyContinue
    if ($found) { return $found.Source }
    return $candidates[0]
}

# The interpreter running this script, used to run the CLI as a child process.
function Get-PowerShellHost {
    try { return [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName }
    catch { return 'powershell.exe' }
}

function New-Cli {
    <# Thin wrapper around the claude-account CLI. #>
    param([string]$Path)

    $cli = [PSCustomObject]@{
        Path   = $null
        PsHost = (Get-PowerShellHost)
    }
    if ($Path) { $cli.Path = $Path } else { $cli.Path = (Find-Cli) }

    Add-Member -InputObject $cli -MemberType ScriptMethod -Name Run -Value {
        param([string[]]$CliArgs)

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        # A .ps1 is not executable; anything else is run directly.
        if ($this.Path -like '*.ps1') {
            $psi.FileName = $this.PsHost
            $psi.Arguments = ('-NoProfile -File "{0}" {1}' -f $this.Path, ($CliArgs -join ' '))
        }
        else {
            $psi.FileName = $this.Path
            $psi.Arguments = ($CliArgs -join ' ')
        }
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true

        try {
            $p = [System.Diagnostics.Process]::Start($psi)
            $out = $p.StandardOutput.ReadToEnd()
            $err = $p.StandardError.ReadToEnd()
            if (-not $p.WaitForExit(20000)) {
                try { $p.Kill() } catch { }
                throw [CliError]::new(('{0} timed out' -f $this.Path))
            }
            return [PSCustomObject]@{ Rc = $p.ExitCode; Out = $out.Trim(); Err = $err.Trim() }
        }
        catch {
            if (Get-CliErrorMessage $_) { throw }
            throw [CliError]::new(('cannot run {0}: {1}' -f $this.Path, $_.Exception.Message))
        }
    }

    Add-Member -InputObject $cli -MemberType ScriptMethod -Name RunJson -Value {
        param([string[]]$CliArgs)
        $r = $this.Run($CliArgs)
        if ($r.Rc -ne 0) {
            throw [CliError]::new((Get-FirstNonEmpty $r.Err $r.Out ('{0} failed ({1})' -f $CliArgs[0], $r.Rc)))
        }
        try { return ($r.Out | ConvertFrom-Json) }
        catch { throw [CliError]::new(('{0} returned invalid JSON: {1}' -f $CliArgs[0], $_.Exception.Message)) }
    }

    Add-Member -InputObject $cli -MemberType ScriptMethod -Name Current -Value {
        return $this.RunJson(@('current', '--json'))
    }
    Add-Member -InputObject $cli -MemberType ScriptMethod -Name Profiles -Value {
        return $this.RunJson(@('list', '--json'))
    }
    Add-Member -InputObject $cli -MemberType ScriptMethod -Name Sessions -Value {
        return $this.RunJson(@('sessions', '--json'))
    }
    Add-Member -InputObject $cli -MemberType ScriptMethod -Name Use -Value {
        param([string]$Name, [bool]$ForceRunning, [bool]$ForceUnsaved, [bool]$DryRun)
        $a = @('use', $Name)
        if ($ForceRunning) { $a += '--force-running' }
        if ($ForceUnsaved) { $a += '--force-unsaved' }
        if ($DryRun) { $a += '--dry-run' }
        return $this.Run($a)
    }
    Add-Member -InputObject $cli -MemberType ScriptMethod -Name Save -Value {
        param([string]$Name)
        return $this.Run(@('save', $Name, '--force'))
    }

    return $cli
}

# Menu label for one profile.
#
# A profile whose stored token has been blanked by a failed refresh is marked, so a
# dead profile is visible before it is clicked rather than only after. ASCII hyphen,
# like every other string in this file: PowerShell 5.1's console encoding mangles
# the em-dash the GTK tray can use.
function Get-ProfileLabel {
    param($Profile)
    $label = Get-Prop $Profile 'name'
    $email = Get-Prop $Profile 'email'
    if ($email) { $label = '{0}   {1}' -f $label, $email }
    # Absent means usable: an older CLI that predates the field must not have every
    # profile painted as dead.
    $usable = $true
    if ($Profile.PSObject.Properties.Name -contains 'usable') {
        $usable = [bool]$Profile.usable
    }
    if (-not $usable) { $label = '{0}   (no token - re-save)' -f $label }
    return $label
}

function Resolve-Switch {
    <#
      Switch to $Name, negotiating each guard through $Ui.

      Every probe is a --dry-run, so nothing is touched until all guards are
      satisfied and the real switch runs last. Returns $true if the switch
      happened.
    #>
    param($Cli, [string]$Name, $Ui)

    $forceRunning = $false
    $forceUnsaved = $false

    while ($true) {
        $r = $Cli.Use($Name, $forceRunning, $forceUnsaved, $true)
        if ($r.Rc -eq 0) { break }

        if ($r.Rc -eq $EX_RUNNING -and (-not $forceRunning)) {
            $s = $null
            try { $s = $Cli.Sessions() }
            catch { if (-not (Get-CliErrorMessage $_)) { throw }; $s = $null }
            $count = 0
            $pids = @()
            if ($s) {
                $c = Get-Prop $s 'count'
                if ($c) { $count = $c }
                $p = Get-Prop $s 'pids'
                if ($p) { $pids = @($p) }
            }
            if (-not $Ui.ConfirmRunning($count, $pids)) { return $false }
            $forceRunning = $true
            continue
        }

        if ($r.Rc -eq $EX_UNSAVED -and (-not $forceUnsaved)) {
            $cur = $null
            try { $cur = $Cli.Current() }
            catch { if (-not (Get-CliErrorMessage $_)) { throw }; $cur = $null }
            $email = Get-FirstNonEmpty (Get-Prop $cur 'email') 'the active account'
            $choice = $Ui.AskUnsaved($email)
            if ($choice -eq 'save') {
                $newName = $Ui.PromptName()
                if (-not $newName) { return $false }
                $sr = $Cli.Save($newName)
                if ($sr.Rc -ne 0) {
                    $null = $Ui.ShowError((Get-FirstNonEmpty $sr.Err $sr.Out 'save failed'))
                    return $false
                }
                continue
            }
            if ($choice -eq 'discard') {
                $forceUnsaved = $true
                continue
            }
            return $false
        }

        $null = $Ui.ShowError((Get-FirstNonEmpty $r.Err $r.Out ('switch failed ({0})' -f $r.Rc)))
        return $false
    }

    $r = $Cli.Use($Name, $forceRunning, $forceUnsaved, $false)
    if ($r.Rc -ne 0) {
        $null = $Ui.ShowError((Get-FirstNonEmpty $r.Err $r.Out ('switch failed ({0})' -f $r.Rc)))
        return $false
    }

    $null = $Ui.Notify(("Now using '{0}'" -f $Name), 'Restart Claude Code to pick this up.')
    return $true
}

# ---------------------------------------------------------------------- ui --

function Initialize-WinForms {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()
}

# A tray icon without shipping an asset: a filled disc with a C on it, drawn at
# runtime. Stock SystemIcons all read as "dialog", which is wrong for an
# identity indicator.
function New-TrayIcon {
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias
        $g.Clear([System.Drawing.Color]::Transparent)
        $brush = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(217, 119, 87))
        $g.FillEllipse($brush, 1, 1, 30, 30)
        $font = New-Object System.Drawing.Font 'Segoe UI', 18, ([System.Drawing.FontStyle]::Bold)
        $fmt = New-Object System.Drawing.StringFormat
        $fmt.Alignment = [System.Drawing.StringAlignment]::Center
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $g.DrawString('C', $font, [System.Drawing.Brushes]::White,
            (New-Object System.Drawing.RectangleF 0, 0, 32, 32), $fmt)
    }
    finally { $g.Dispose() }
    # FromHandle does not own the HICON, so it stays valid after the bitmap goes;
    # the handle lives for the process, which is the icon's lifetime anyway.
    $icon = [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
    $bmp.Dispose()
    return $icon
}

# A modal choice with the buttons this flow actually needs. MessageBox only
# offers Yes/No/Cancel, and "Yes" is the wrong label for "discard the
# credentials of the account you are logged in to".
function Show-ChoiceDialog {
    param([string]$Title, [string]$Text, [string]$Detail, [string[]]$Choices, [int]$DefaultIndex = 0)

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $Title
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true
    $form.ClientSize = New-Object System.Drawing.Size 460, 150
    $form.Padding = New-Object System.Windows.Forms.Padding 12

    $head = New-Object System.Windows.Forms.Label
    $head.Text = $Text
    $head.Font = New-Object System.Drawing.Font $form.Font.FontFamily, 10, ([System.Drawing.FontStyle]::Bold)
    $head.SetBounds(12, 12, 436, 20)
    $form.Controls.Add($head)

    $body = New-Object System.Windows.Forms.Label
    $body.Text = $Detail
    $body.SetBounds(12, 36, 436, 62)
    $form.Controls.Add($body)

    # Each button records its own index. Reading it back from the form afterwards
    # (via ActiveControl or DialogResult) cannot distinguish three buttons.
    $answer = @{ Picked = -1 }

    $width = 120
    $gap = 8
    # Commit buttons right-aligned as a group, laid out in the order given, so
    # they read left to right the way Windows dialogs do.
    $x = 448 - ($Choices.Count * $width) - (($Choices.Count - 1) * $gap)
    for ($i = 0; $i -lt $Choices.Count; $i++) {
        $index = $i
        $b = New-Object System.Windows.Forms.Button
        $b.Text = $Choices[$i]
        $b.SetBounds($x, 108, $width, 28)
        $b.add_Click({
            $answer.Picked = $index
            $form.Close()
        }.GetNewClosure())
        $form.Controls.Add($b)
        if ($i -eq $DefaultIndex) { $form.AcceptButton = $b }
        if ($i -eq $Choices.Count - 1) { $form.CancelButton = $b }
        $x = $x + $width + $gap
    }

    $null = $form.ShowDialog()
    $form.Dispose()
    return $answer.Picked
}

function New-WinFormsUi {
    param($NotifyIcon)

    $ui = [PSCustomObject]@{ Icon = $NotifyIcon }

    Add-Member -InputObject $ui -MemberType ScriptMethod -Name ConfirmRunning -Value {
        param([int]$Count, $Pids)
        $plural = 'sessions'
        if ($Count -eq 1) { $plural = 'session' }
        $detail = ("A running session rewrites ~\.claude.json when it exits, which may undo " +
            "this switch. IDE and VS Code extension sessions count too.`r`n`r`nPIDs: {0}" -f (@($Pids) -join ' '))
        $picked = Show-ChoiceDialog -Title 'Claude Account' `
            -Text ('Claude Code is running ({0} {1}).' -f $Count, $plural) `
            -Detail $detail -Choices @('Switch anyway', 'Cancel') -DefaultIndex 1
        return ($picked -eq 0)
    }

    Add-Member -InputObject $ui -MemberType ScriptMethod -Name AskUnsaved -Value {
        param([string]$Email)
        $detail = ("{0} would lose its credentials, and you would have to log in again." +
            "`r`n`r`nSave it as a profile first?") -f $Email
        $picked = Show-ChoiceDialog -Title 'Claude Account' `
            -Text 'The active account has no saved profile.' `
            -Detail $detail -Choices @('Save first', 'Discard it', 'Cancel') -DefaultIndex 0
        if ($picked -eq 0) { return 'save' }
        if ($picked -eq 1) { return 'discard' }
        return 'cancel'
    }

    Add-Member -InputObject $ui -MemberType ScriptMethod -Name PromptName -Value {
        $form = New-Object System.Windows.Forms.Form
        $form.Text = 'Save current account'
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $form.MaximizeBox = $false
        $form.MinimizeBox = $false
        $form.TopMost = $true
        $form.ClientSize = New-Object System.Drawing.Size 380, 120

        $label = New-Object System.Windows.Forms.Label
        $label.Text = 'Profile name (letters, digits, . _ -):'
        $label.SetBounds(12, 14, 356, 20)
        $form.Controls.Add($label)

        $entry = New-Object System.Windows.Forms.TextBox
        $entry.SetBounds(12, 38, 356, 24)
        $form.Controls.Add($entry)

        $save = New-Object System.Windows.Forms.Button
        $save.Text = 'Save'
        $save.SetBounds(196, 78, 80, 28)
        $save.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $form.Controls.Add($save)
        $form.AcceptButton = $save

        $cancel = New-Object System.Windows.Forms.Button
        $cancel.Text = 'Cancel'
        $cancel.SetBounds(284, 78, 80, 28)
        $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $form.Controls.Add($cancel)
        $form.CancelButton = $cancel

        $result = $form.ShowDialog()
        $name = $entry.Text.Trim()
        $form.Dispose()
        if ($result -eq [System.Windows.Forms.DialogResult]::OK -and $name) { return $name }
        return $null
    }

    Add-Member -InputObject $ui -MemberType ScriptMethod -Name ShowError -Value {
        param([string]$Message)
        $null = [System.Windows.Forms.MessageBox]::Show($Message, 'Claude Account',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error)
    }

    Add-Member -InputObject $ui -MemberType ScriptMethod -Name Notify -Value {
        param([string]$Title, [string]$Body = '')
        if ($this.Icon) {
            $this.Icon.ShowBalloonTip(5000, $Title, $Body, [System.Windows.Forms.ToolTipIcon]::Info)
        }
    }

    return $ui
}

# -------------------------------------------------------------------- tray --

function Start-Tray {
    param($Cli)

    Initialize-WinForms

    $icon = New-Object System.Windows.Forms.NotifyIcon
    $icon.Icon = New-TrayIcon
    $icon.Visible = $true
    $icon.Text = 'Claude Account'

    $ui = New-WinFormsUi -NotifyIcon $icon
    $ctx = New-Object System.Windows.Forms.ApplicationContext

    # Shared mutable state for the handlers, which cannot close over locals the
    # way GLib callbacks do.
    $state = [PSCustomObject]@{
        Cli        = $Cli
        Ui         = $ui
        Icon       = $icon
        Context    = $ctx
        Changed    = $false
        ChangedAt  = [datetime]::MinValue
        Watchers   = @()
    }

    $rebuild = {
        $menu = New-Object System.Windows.Forms.ContextMenuStrip
        $cur = $null
        $data = $null
        $failed = $null
        try {
            $cur = $state.Cli.Current()
            $data = $state.Cli.Profiles()
        }
        catch {
            $failed = Get-CliErrorMessage $_
            if (-not $failed) { throw }
        }

        if ($failed) {
            $item = $menu.Items.Add(('error: {0}' -f $failed))
            $item.Enabled = $false
        }
        else {
            $header = 'logged out'
            if (-not (Get-Prop $cur 'logged_out')) {
                $header = Get-FirstNonEmpty (Get-Prop $cur 'email') 'unknown account'
                $org = Get-Prop $cur 'org'
                if ($org) { $header = '{0}  ({1})' -f $header, $org }
                if (-not (Get-Prop $cur 'profile')) { $header = '{0}  -- unsaved' -f $header }
            }
            $h = $menu.Items.Add($header)
            $h.Enabled = $false
            $null = $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

            $profiles = @(Get-Prop $data 'profiles')
            if ($profiles.Count -eq 0) {
                $empty = $menu.Items.Add('No profiles yet - save the current account')
                $empty.add_Click({ & $script:doSave }.GetNewClosure())
            }
            else {
                foreach ($p in $profiles) {
                    $item = $menu.Items.Add((Get-ProfileLabel $p))
                    # Unlike GTK's RadioMenuItem, setting Checked here raises no
                    # click event, so there is no spurious-switch hazard to guard.
                    $item.Checked = [bool](Get-Prop $p 'active')
                    $name = Get-Prop $p 'name'
                    $item.add_Click({ & $script:doSwitch $name }.GetNewClosure())
                }
            }
        }

        $null = $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $saveItem = $menu.Items.Add('Save current account...')
        $saveItem.add_Click({ & $script:doSave }.GetNewClosure())
        $refresh = $menu.Items.Add('Refresh')
        $refresh.add_Click({ & $script:doRebuild }.GetNewClosure())
        $null = $menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $quit = $menu.Items.Add('Quit')
        $quit.add_Click({
            $state.Icon.Visible = $false
            foreach ($w in $state.Watchers) { $w.EnableRaisingEvents = $false; $w.Dispose() }
            $state.Context.ExitThread()
        }.GetNewClosure())

        $old = $state.Icon.ContextMenuStrip
        $state.Icon.ContextMenuStrip = $menu
        if ($old) { $old.Dispose() }

        $label = 'logged out'
        if ($failed) { $label = 'error' }
        elseif (-not (Get-Prop $cur 'logged_out')) {
            $label = Get-FirstNonEmpty (Get-Prop $cur 'email') '?'
        }
        $state.Icon.Text = ('Claude Account - {0}' -f $label)
    }

    $script:doRebuild = $rebuild
    $script:doSwitch = {
        param([string]$Name)
        try { $null = Resolve-Switch $state.Cli $Name $state.Ui }
        catch {
            $m = Get-CliErrorMessage $_
            if (-not $m) { throw }
            $null = $state.Ui.ShowError($m)
        }
        & $script:doRebuild
    }
    $script:doSave = {
        $name = $state.Ui.PromptName()
        if ($name) {
            $r = $state.Cli.Save($name)
            if ($r.Rc -ne 0) { $null = $state.Ui.ShowError((Get-FirstNonEmpty $r.Err $r.Out 'save failed')) }
            else { $null = $state.Ui.Notify(("Saved '{0}'" -f $name)) }
        }
        & $script:doRebuild
    }

    & $rebuild

    # Live sessions rewrite ~\.claude.json constantly, so coalesce. The watcher
    # fires on a threadpool thread; it only stamps a time, and a UI-thread timer
    # does the rebuild, so no control is touched off-thread.
    $cfg = $env:CCA_CONFIG_DIR
    if (-not $cfg) { $cfg = Join-Path $HOME '.claude' }
    $identity = $env:CCA_IDENTITY_FILE
    if (-not $identity) { $identity = Join-Path $HOME '.claude.json' }

    $onChange = {
        $state.Changed = $true
        $state.ChangedAt = [datetime]::UtcNow
    }.GetNewClosure()

    foreach ($spec in @(
            @{ Path = $cfg; Filter = '*'; Recurse = $true },
            @{ Path = (Split-Path -Parent $identity); Filter = (Split-Path -Leaf $identity); Recurse = $false })) {
        if (-not (Test-Path -LiteralPath $spec.Path -PathType Container)) { continue }
        try {
            $w = New-Object System.IO.FileSystemWatcher $spec.Path, $spec.Filter
            $w.IncludeSubdirectories = $spec.Recurse
            $w.NotifyFilter = [System.IO.NotifyFilters]::LastWrite -bor
                              [System.IO.NotifyFilters]::FileName -bor
                              [System.IO.NotifyFilters]::DirectoryName
            $w.add_Changed($onChange)
            $w.add_Created($onChange)
            $w.add_Deleted($onChange)
            $w.add_Renamed($onChange)
            $w.EnableRaisingEvents = $true
            $state.Watchers += $w
        }
        catch { }
    }

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 500
    $timer.add_Tick({
        if (-not $state.Changed) { return }
        if (([datetime]::UtcNow - $state.ChangedAt).TotalMilliseconds -lt 1000) { return }
        $state.Changed = $false
        & $script:doRebuild
    }.GetNewClosure())
    $timer.Start()

    [System.Windows.Forms.Application]::Run($ctx)

    $timer.Stop()
    $icon.Dispose()
}

function Invoke-Main {
    $cli = New-Cli
    if (-not (Test-Path -LiteralPath $cli.Path -PathType Leaf)) {
        [Console]::Error.WriteLine(('{0}: {1} not found' -f $APP_ID, $cli.Path))
        return 1
    }

    # Autostart plus a manual launch would give two icons.
    $created = $false
    $mutex = New-Object System.Threading.Mutex($true, $MUTEX_NAME, [ref]$created)
    if (-not $created) {
        [Console]::Error.WriteLine(('{0}: already running' -f $APP_ID))
        return 0
    }

    try { Start-Tray -Cli $cli }
    finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
    return 0
}

# Dot-sourcing (the tests) must not start a tray.
if ($MyInvocation.InvocationName -ne '.') {
    exit (Invoke-Main)
}
