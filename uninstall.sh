#!/usr/bin/env bash
# Remove the symlinks, launcher entries, and running tray.
#
# Deliberately does NOT touch ~/.claude/auth-profiles — those are your saved
# credentials, and deleting them would force a fresh /login for every account.
# The script prints where they are so you can remove them yourself if you want.

set -euo pipefail

BINDIR="${BINDIR:-$HOME/.local/bin}"
AUTOSTART_DIR="${AUTOSTART_DIR:-$HOME/.config/autostart}"
APPS_DIR="${APPS_DIR:-$HOME/.local/share/applications}"
STORE="${CCA_CONFIG_DIR:-$HOME/.claude}/auth-profiles"

say() { printf '  %s\n' "$1"; }

echo "stopping the tray"
found=0
for cmdline in /proc/[0-9]*/cmdline; do
  pid=${cmdline#/proc/}; pid=${pid%/cmdline}
  [ "$pid" = "$$" ] && continue
  # Resolve the executable rather than matching the command line: a pattern match
  # would also match this script's own process.
  exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || continue
  case $exe in *python3*) ;; *) continue ;; esac
  tr '\0' ' ' < "$cmdline" 2>/dev/null | grep -q 'claude-account-tray' || continue
  kill "$pid" 2>/dev/null && { say "stopped pid $pid"; found=1; }
done
[ "$found" -eq 1 ] || say "not running"

echo
echo "removing files"
for f in "$BINDIR/claude-account" "$BINDIR/claude-account-tray" \
         "$AUTOSTART_DIR/claude-account-tray.desktop" \
         "$APPS_DIR/claude-account-tray.desktop"; do
  if [ -e "$f" ] || [ -L "$f" ]; then
    rm -f "$f"
    say "removed $f"
  fi
done

echo
if [ -d "$STORE" ]; then
  echo "your saved credentials were left in place:"
  say "$STORE"
  say "remove them yourself with:  rm -rf '$STORE'"
  say "(each account would then need a fresh /login)"
else
  echo "no saved profiles found."
fi
