# Run both Windows suites. Everything is sandboxed in a temp directory except a
# handful of explicitly read-only checks against the real config.
#
# The CLI suite is tests/claude-account.test.sh -- the same file the bash
# implementation answers to, pointed at the PowerShell one. It needs bash and jq,
# both of which come with Git for Windows (jq from 2.40 onwards; otherwise
# `winget install jqlang.jq`).

$ErrorActionPreference = 'Continue'

$HERE = Split-Path -Parent $MyInvocation.MyCommand.Path
$failed = 0

Write-Host ''
Write-Host '=== CLI (shared suite, driving claude-account.ps1) ==='
$bash = Get-Command bash -ErrorAction SilentlyContinue
$jq = Get-Command jq -ErrorAction SilentlyContinue
if (-not $bash) {
    Write-Host '  skipped: bash not found (install Git for Windows)' -ForegroundColor Yellow
    $failed = 1
}
elseif (-not $jq) {
    Write-Host '  skipped: jq not found (winget install jqlang.jq)' -ForegroundColor Yellow
    $failed = 1
}
else {
    Set-Location $HERE
    # Forward slashes: bash cannot stat C:\a\b, and cygpath -m normalizes
    # C:/a/b to itself, so this one spelling works on both sides.
    $env:SCRIPT = ($HERE -replace '\\', '/') + '/bin/claude-account.ps1'
    & $bash.Source (($HERE -replace '\\', '/') + '/tests/claude-account.test.sh')
    if ($LASTEXITCODE -ne 0) { $failed = 1 }
    Remove-Item Env:\SCRIPT -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host '=== tray ==='
& (Join-Path $HERE 'tests/claude-account-tray.test.ps1')
if ($LASTEXITCODE -ne 0) { $failed = 1 }

Write-Host ''
if ($failed -eq 0) {
    Write-Host 'all suites passed'
    exit 0
}
Write-Host 'FAILURES - see above' -ForegroundColor Red
exit 1
