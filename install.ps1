# Install claude-account and its tray icon for the current user, on Windows.
#
# Writes .cmd shims rather than copying the scripts, so `git pull` updates the
# installed tool with no reinstall -- the same property install.sh gets from
# symlinks, which on Windows need Developer Mode or an elevated shell. The shims
# also carry -ExecutionPolicy Bypass, so a Restricted machine policy does not
# have to be changed to use this.
#
# Nothing is installed system-wide and nothing needs Administrator.

[CmdletBinding()]
param(
    [switch]$Force,
    [switch]$NoAutostart,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'

if ($Help) {
    @"
usage: .\install.ps1 [-Force] [-NoAutostart]

  -Force          overwrite existing shims and shortcuts
  -NoAutostart    install the launcher but do not start the tray at login

env:
  CCA_BINDIR      where to write the shims (default `$HOME\.local\bin)
"@
    exit 0
}

$HERE = Split-Path -Parent $MyInvocation.MyCommand.Path
$BINDIR = $env:CCA_BINDIR
# ~\.local\bin is where Claude Code's own native installer puts its launcher, so
# it is usually already on PATH for anyone running Claude Code.
if (-not $BINDIR) { $BINDIR = Join-Path $HOME '.local\bin' }

function Say { param([string]$T) Write-Host ('  ' + $T) }
function Warn { param([string]$T) Write-Host ('  ! ' + $T) -ForegroundColor Yellow }

# ---------------------------------------------------------------- preflight --

Write-Host 'checking requirements'

$v = $PSVersionTable.PSVersion
if ($v.Major -lt 5) {
    Warn ("Windows PowerShell 5.1 or later is required (found {0})" -f $v)
    exit 1
}
Say ("PowerShell {0}" -f $v)

# The CLI has no dependencies at all: JSON parsing, process enumeration and
# permissions all come from PowerShell and Windows themselves.
Say 'claude-account.ps1 needs nothing installed'

if (Get-Command bash -ErrorAction SilentlyContinue) {
    Say 'bash found (only needed to run the test suite)'
}
else {
    Say 'bash not found -- fine for using the tool; the test suite needs Git for Windows'
}

# --------------------------------------------------------------------- shims --

Write-Host ''
Write-Host ("writing shims into {0}" -f $BINDIR)
$null = New-Item -ItemType Directory -Path $BINDIR -Force

$shims = @(
    @{ Name = 'claude-account.cmd'; Target = (Join-Path $HERE 'bin\claude-account.ps1'); Hidden = $false },
    @{ Name = 'claude-account-tray.cmd'; Target = (Join-Path $HERE 'bin\claude-account-tray.ps1'); Hidden = $true }
)

foreach ($shim in $shims) {
    $path = Join-Path $BINDIR $shim.Name
    if ((Test-Path -LiteralPath $path) -and (-not $Force)) {
        $existing = Get-Content -LiteralPath $path -Raw -ErrorAction SilentlyContinue
        if ($existing -notlike '*claude-account*') {
            Warn ("{0} exists and was not written by this installer -- pass -Force to replace it" -f $path)
            continue
        }
    }
    $style = ''
    if ($shim.Hidden) { $style = ' -WindowStyle Hidden' }
    $body = @"
@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass$style -File "$($shim.Target)" %*
"@
    Set-Content -LiteralPath $path -Value $body -Encoding ascii
    Say ('{0} -> {1}' -f $path, $shim.Target)
}

$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if (-not $userPath) { $userPath = '' }
$onPath = ($userPath -split ';' | Where-Object { $_.TrimEnd('\') -ieq $BINDIR.TrimEnd('\') })
if (-not $onPath) {
    Warn ("{0} is not on your PATH. Add it with:" -f $BINDIR)
    Warn ('  [Environment]::SetEnvironmentVariable(''Path'', "$([Environment]::GetEnvironmentVariable(''Path'',''User''));' + $BINDIR + '", ''User'')')
    Warn '  then open a new terminal.'
}

# ---------------------------------------------------------------- shortcuts --

Write-Host ''
Write-Host 'installing launcher'

function New-TrayShortcut {
    param([string]$Path)
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($Path)
    $lnk.TargetPath = 'powershell.exe'
    $lnk.Arguments = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f `
        (Join-Path $HERE 'bin\claude-account-tray.ps1'))
    $lnk.WorkingDirectory = $HERE
    $lnk.Description = 'Switch Claude Code accounts from the tray'
    # 7 = minimized, so the host console does not take focus on login.
    $lnk.WindowStyle = 7
    $lnk.Save()
}

$programs = [Environment]::GetFolderPath('Programs')
$launcher = Join-Path $programs 'Claude Account Tray.lnk'
New-TrayShortcut -Path $launcher
Say $launcher

if ($NoAutostart) {
    Say 'skipping autostart (-NoAutostart)'
}
else {
    $startup = [Environment]::GetFolderPath('Startup')
    $auto = Join-Path $startup 'Claude Account Tray.lnk'
    New-TrayShortcut -Path $auto
    Say ('{0} (starts at login)' -f $auto)
}

# ------------------------------------------------------------------ summary --

Write-Host ''
Write-Host 'installed.'
Write-Host ''
Write-Host 'next:'
Write-Host '  1. Snapshot the account you are logged in as:'
Write-Host '       claude-account save work'
Write-Host "  2. Run 'claude', use /login for the other account, quit, then:"
Write-Host '       claude-account save personal'
Write-Host '  3. Switch any time:  claude-account use work'
Write-Host ''
Write-Host '  Confirm the running-session guard sees your sessions -- its install'
Write-Host '  paths are inferred, not measured, so this is worth checking once:'
Write-Host '       claude-account sessions --diagnose'
Write-Host ''
Write-Host '  Start the tray now without logging out:'
Write-Host ('       Start-Process -WindowStyle Hidden powershell -ArgumentList ''-NoProfile'',''-ExecutionPolicy'',''Bypass'',''-File'',''{0}''' -f (Join-Path $HERE 'bin\claude-account-tray.ps1'))
