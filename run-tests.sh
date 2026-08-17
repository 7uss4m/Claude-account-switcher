#!/usr/bin/env bash
# Run both suites. Everything is sandboxed in a temp directory except a handful of
# explicitly read-only checks against the real config.

set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
rc=0

echo "═══ CLI ═══"
"$HERE/tests/claude-account.test.sh" || rc=1

echo
echo "═══ tray ═══"
"$HERE/tests/claude-account-tray.test.py" || rc=1

# The Windows implementations, if a PowerShell is available. Not the real target
# platform -- Win32_Process, icacls and 5.1 itself are only exercised on Windows
# -- but it does verify the JSON handling, the store layout, the guard flow and
# every exit code against the same suite the bash implementation answers to.
if command -v pwsh >/dev/null 2>&1; then
  echo
  echo "═══ PowerShell parse check ═══"
  # install.ps1 and the tray's WinForms paths are not executed by any suite, so
  # a syntax error in them would otherwise only surface on a real Windows box.
  pwsh -NoProfile -Command '
    $bad = 0
    Get-ChildItem -Path . -Recurse -Filter *.ps1 | ForEach-Object {
      $errs = $null
      $null = [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$errs)
      if ($errs.Count) {
        $bad = 1
        Write-Host ("  FAIL " + $_.Name)
        $errs | ForEach-Object { Write-Host ("       line " + $_.Extent.StartLineNumber + ": " + $_.Message) }
      } else { Write-Host ("  ok   " + $_.Name) }
    }
    exit $bad' || rc=1

  echo
  echo "═══ CLI (PowerShell port) ═══"
  SCRIPT="$HERE/bin/claude-account.ps1" "$HERE/tests/claude-account.test.sh" || rc=1

  echo
  echo "═══ tray (PowerShell port) ═══"
  pwsh -NoProfile -File "$HERE/tests/claude-account-tray.test.ps1" || rc=1
fi

echo
if [ "$rc" -eq 0 ]; then
  echo "all suites passed"
else
  echo "FAILURES — see above" >&2
fi
exit "$rc"
