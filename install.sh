#!/usr/bin/env bash
# Install claude-account and its tray icon for the current user.
#
# Symlinks (rather than copies) both executables, so `git pull` updates the
# installed tool with no reinstall. Nothing is installed system-wide and nothing
# needs root.

set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

BINDIR="${BINDIR:-$HOME/.local/bin}"
AUTOSTART_DIR="${AUTOSTART_DIR:-$HOME/.config/autostart}"
APPS_DIR="${APPS_DIR:-$HOME/.local/share/applications}"

FORCE=0
NO_AUTOSTART=0
for arg in "$@"; do
  case $arg in
    --force) FORCE=1 ;;
    --no-autostart) NO_AUTOSTART=1 ;;
    -h | --help)
      cat <<EOF
usage: ./install.sh [--force] [--no-autostart]

  --force          overwrite existing regular files (symlinks are always replaced)
  --no-autostart   install the launcher but do not start the tray at login

env:
  BINDIR           where to symlink the executables (default ~/.local/bin)
  AUTOSTART_DIR    default ~/.config/autostart
  APPS_DIR         default ~/.local/share/applications
EOF
      exit 0
      ;;
    *)
      echo "install.sh: unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

say()  { printf '  %s\n' "$1"; }
warn() { printf '  ! %s\n' "$1" >&2; }

# ------------------------------------------------------------------ preflight --

echo "checking requirements"
missing=0
if command -v jq >/dev/null 2>&1; then
  say "jq found"
else
  warn "jq is required by claude-account (dnf install jq / apt install jq)"
  missing=1
fi

if command -v python3 >/dev/null 2>&1; then
  say "python3 found"
else
  warn "python3 is required by the tray"
  missing=1
fi

tray_ok=1
if ! python3 - <<'PY' 2>/dev/null
import gi
gi.require_version("Gtk", "3.0")
gi.require_version("AppIndicator3", "0.1")
from gi.repository import AppIndicator3, Gtk  # noqa: F401
PY
then
  warn "python GTK3 + AppIndicator3 bindings not found — the CLI will work, the tray will not."
  warn "  Fedora: dnf install python3-gobject libappindicator-gtk3"
  warn "  Debian/Ubuntu: apt install python3-gi gir1.2-ayatanaappindicator3-0.1"
  tray_ok=0
else
  say "GTK3 + AppIndicator3 bindings found"
fi

[ "$missing" -eq 0 ] || { echo "install aborted: missing requirements" >&2; exit 1; }

# --------------------------------------------------------------- executables --

echo
echo "linking executables into $BINDIR"
mkdir -p "$BINDIR"
for exe in claude-account claude-account-tray; do
  target="$HERE/bin/$exe"
  link="$BINDIR/$exe"
  if [ -e "$link" ] && [ ! -L "$link" ] && [ "$FORCE" -eq 0 ]; then
    warn "$link exists and is not a symlink — pass --force to replace it"
    continue
  fi
  ln -sfn "$target" "$link"
  say "$link -> $target"
done

case ":$PATH:" in
  *":$BINDIR:"*) ;;
  *) warn "$BINDIR is not on your PATH — add it, or call the tools by full path" ;;
esac

# Copies installed before this repo existed would shadow or diverge from it.
for legacy in "$HOME/.claude/bin/claude-account" "$HOME/.claude/bin/claude-account-tray"; do
  if [ -e "$legacy" ] && [ ! -L "$legacy" ]; then
    warn "an older copy exists at $legacy — delete it so there is one source of truth"
  fi
done

# ------------------------------------------------------------ desktop entries --

echo
echo "installing launcher"
exec_path="$BINDIR/claude-account-tray"
mkdir -p "$APPS_DIR"
sed "s|@EXEC@|$exec_path|" "$HERE/share/claude-account-tray.desktop.in" \
  > "$APPS_DIR/claude-account-tray.desktop"
say "$APPS_DIR/claude-account-tray.desktop"

if [ "$NO_AUTOSTART" -eq 1 ]; then
  say "skipping autostart (--no-autostart)"
else
  mkdir -p "$AUTOSTART_DIR"
  sed "s|@EXEC@|$exec_path|" "$HERE/share/claude-account-tray.desktop.in" \
    > "$AUTOSTART_DIR/claude-account-tray.desktop"
  say "$AUTOSTART_DIR/claude-account-tray.desktop (starts at login)"
fi

# ------------------------------------------------------------------- summary --

echo
echo "installed."
echo
echo "next:"
echo "  1. Snapshot the account you are logged in as:"
echo "       claude-account save work"
echo "  2. Run 'claude', use /login for the other account, quit, then:"
echo "       claude-account save personal"
echo "  3. Switch any time:  claude-account use work"
if [ "$tray_ok" -eq 1 ]; then
  echo
  echo "  Start the tray now without logging out:"
  echo "       setsid nohup $exec_path >/dev/null 2>&1 < /dev/null &"
fi
