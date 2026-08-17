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

echo
if [ "$rc" -eq 0 ]; then
  echo "all suites passed"
else
  echo "FAILURES — see above" >&2
fi
exit "$rc"
