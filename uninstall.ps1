# Remove what install.ps1 wrote, on Windows.
#
# Deliberately leaves your saved profiles alone -- they are the only copy of
# those credentials, and this tool never calls /logout, so deleting them is the
# one action here that cannot be undone.

[CmdletBinding()]
param([switch]$Help)

$ErrorActionPreference = 'Stop'

if ($Help) {
    @"
usage: .\uninstall.ps1

env:
  CCA_BINDIR      where the shims were written (default `$HOME\.local\bin)
"@
    exit 0
}

$BINDIR = $env:CCA_BINDIR
if (-not $BINDIR) { $BINDIR = Join-Path $HOME '.local\bin' }

function Say { param([string]$T) Write-Host ('  ' + $T) }

$STORE = Join-Path $HOME '.claude\auth-profiles'
if ($env:CCA_CONFIG_DIR) { $STORE = Join-Path $env:CCA_CONFIG_DIR 'auth-profiles' }

Write-Host 'stopping the tray'
$stopped = 0
foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
    $cmd = $p.CommandLine
    if (-not $cmd) { continue }
    if ($p.ProcessId -eq $PID) { continue }
    # The name must match too: an editor opened on the tray script also has it
    # in its command line, and killing your editor is not uninstalling.
    if ($p.Name -notlike 'powershell*' -and $p.Name -notlike 'pwsh*') { continue }
    if ($cmd -like '*claude-account-tray.ps1*') {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; $stopped++ } catch { }
    }
}
if ($stopped -gt 0) { Say ("stopped {0} tray process(es)" -f $stopped) } else { Say 'not running' }

Write-Host ''
Write-Host 'removing shims'
foreach ($name in @('claude-account.cmd', 'claude-account-tray.cmd')) {
    $path = Join-Path $BINDIR $name
    if (Test-Path -LiteralPath $path) {
        $body = Get-Content -LiteralPath $path -Raw -ErrorAction SilentlyContinue
        if ($body -like '*claude-account*') {
            Remove-Item -LiteralPath $path -Force
            Say ('removed {0}' -f $path)
        }
        else {
            Say ('left {0} alone (not written by this installer)' -f $path)
        }
    }
}

Write-Host ''
Write-Host 'removing shortcuts'
foreach ($dir in @([Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('Startup'))) {
    $lnk = Join-Path $dir 'Claude Account Tray.lnk'
    if (Test-Path -LiteralPath $lnk) {
        Remove-Item -LiteralPath $lnk -Force
        Say ('removed {0}' -f $lnk)
    }
}

Write-Host ''
Write-Host 'uninstalled.'
if (Test-Path -LiteralPath $STORE) {
    $count = @(Get-ChildItem -LiteralPath $STORE -Directory -ErrorAction SilentlyContinue).Count
    Write-Host ''
    Write-Host ('Your {0} saved profile(s) are untouched, at:' -f $count)
    Write-Host ('  {0}' -f $STORE)
    Write-Host 'Delete that directory yourself if you want them gone. Nothing else holds'
    Write-Host 'those credentials, and no /logout was ever issued for them.'
}
