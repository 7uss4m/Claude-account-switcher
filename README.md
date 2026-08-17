# Claude Account Switcher

Switch between Claude Code accounts without losing any account's credentials — from the
command line, or from a system-tray icon.

Claude Code has no account switcher. `/login` overwrites the stored tokens in place, so
signing in as a second account discards the first one's credentials and forces a re-login
to get back. `/logout` is worse: it can revoke the session server-side, invalidating any
copy of those tokens.

This tool snapshots the two files that hold a login and swaps them. **It never calls
`/logout`**, so nothing is revoked and every snapshot stays usable.

```
$ claude-account save work
saved 'work' — you@company.com (Company)

$ claude-account list
* work           you@company.com                    Company
  personal       you@personal.com

$ claude-account use personal
refreshed snapshot of 'work'
now 'personal' — you@personal.com
restart Claude Code to pick this up.
```

## What a Claude Code login actually is

Two locations, and nothing else:

| Path | Role |
|---|---|
| `~/.claude/.credentials.json` | OAuth access + refresh tokens |
| `~/.claude.json` → `userID`, `oauthAccount` | Cached identity (account UUID, email, org) |

Profiles are stored as `~/.claude/auth-profiles/<name>/{credentials.json,identity.json}`,
directory mode `700`, files `600` — the same protection the live credentials file has.

Only those two keys of `~/.claude.json` are ever written. That file also holds your project
history and MCP configuration, which is left untouched.

## Requirements

- `bash`, `jq`
- Linux (the running-session guard reads `/proc`)
- For the tray: Python 3, GTK 3, and AppIndicator3 bindings
  - Fedora: `dnf install python3-gobject libappindicator-gtk3`
  - Debian/Ubuntu: `apt install python3-gi gir1.2-ayatanaappindicator3-0.1`

The tray speaks StatusNotifierItem, so it works on KDE Plasma out of the box. On GNOME it
needs an AppIndicator extension.

## Install

```bash
git clone <this repo> Claude-account-switcher
cd Claude-account-switcher
./install.sh
```

`install.sh` symlinks `bin/claude-account` and `bin/claude-account-tray` into
`~/.local/bin` (override with `BINDIR=`), so `git pull` updates the installed tool with no
reinstall. It also installs a launcher entry and an autostart entry for the tray; pass
`--no-autostart` to skip the latter. Nothing is installed system-wide and nothing needs
root.

Remove everything with `./uninstall.sh` — which deliberately leaves your saved profiles
alone and tells you where they are.

## Getting started

```bash
claude-account save work            # snapshot the account you are on now
# run: claude  →  /login as the other account  →  quit
claude-account save personal
claude-account use work             # switch back, any time
```

`save` is additive and safe to run with sessions open. Renaming a profile is just `mv`
inside `~/.claude/auth-profiles/`.

**Restart Claude Code after a switch.** A running session already holds its credentials in
memory and is unaffected.

## CLI

| Command | |
|---|---|
| `save <name> [--force]` | Snapshot the logged-in account. Refuses to overwrite without `--force`. |
| `list [--json]` | All profiles, `*` marking the active one. |
| `current [--json]` | The active account, and which profile it matches. |
| `use <name> [flags]` | Auto-snapshot the outgoing account, then restore `<name>`. |
| `rm <name> [--yes]` | Delete a profile. |
| `sessions [--json]` | PIDs of running Claude Code processes. |

`use` flags: `--force-running`, `--force-unsaved`, `--force` (both), `--dry-run`.

Exit codes: `0` success, `1` error, `10` blocked because Claude Code is running, `11`
blocked because the active account has no profile.

## Tray

Left-click the icon:

```
  you@company.com  (Company)          ← active account, disabled
  ─────────────────────
  ● work      you@company.com          ← click to switch
  ○ personal  you@personal.com
  ─────────────────────
  Save current account…
  Refresh
  ─────────────────────
  Quit
```

The tray owns no credential logic — every operation shells out to `claude-account`, so the
CLI's test suite covers everything that touches your tokens. It cannot log in: adding an
account means `/login` in a terminal, then **Save current account…**. It never kills your
sessions either; quitting them stays your decision.

A debounced file monitor keeps the checkmark accurate when you `/login` elsewhere
(measured: ~1.3s after an external change).

## Safety

Five guards, in the order you'll meet them:

1. **`/logout` is never called**, so no snapshot is invalidated server-side.
2. **Switching is refused while Claude Code is running.** A live session rewrites
   `~/.claude.json` when it exits and would undo the swap. IDE and VS Code extension
   sessions count. Override with `--force-running`.
3. **Switching away from an unsaved account is refused**, so a live login is never silently
   discarded. Override with `--force-unsaved`.
4. **Writes are atomic** — temp file in the same directory, `chmod 600`, then `rename`. A
   crash mid-switch leaves the previous file intact.
5. **A logged-out state is reported, not treated as an error.**

Claude Code rotates its refresh token as you use it, so a snapshot taken weeks ago goes
stale. `use` therefore re-snapshots the outgoing account on every switch, keeping each
profile's tokens current.

**One thing no test can prove for you:** that Claude Code accepts a restored snapshot after
the other account has been in use for a while — that depends on server-side token validity,
not on file mechanics. Your first real switch is the live test. If a restored token is ever
rejected, recovery is just `/login` again; nothing is lost, because `/logout` is never
called.

## Tests

```bash
./run-tests.sh
```

106 assertions: 65 for the CLI, 41 for the tray. Both sandbox through `CCA_CONFIG_DIR` and
`CCA_IDENTITY_FILE` pointed at a temp directory, so your real login is never touched; a
handful of read-only checks run against the real config and assert it is byte-identical
afterward.

The tray suite is headless. `resolve_switch()` is a pure function taking a CLI and a UI
object, so a stubbed CLI that records argv can verify all nine guard-negotiation paths with
no display and no tray — including that nothing mutates until every guard is satisfied.

## Notes

- Switch dialogs open without a parent window, so on Wayland they can appear behind other
  windows. If a click seems to do nothing, look for a hidden dialog.
- Detecting a running Claude Code CLI is harder than it looks, and the naive approaches all
  fail: `pgrep -f claude` matches the unrelated Claude Desktop app, a path pattern matches
  the checking process's own command line, and the native installer names its binary after
  the version (`2.1.233`) rather than `claude` — while the VS Code extension ships its own
  copy elsewhere. The check resolves `/proc/<pid>/exe` and skips its own PID. See
  [docs/design.md](docs/design.md).

## License

MIT — see [LICENSE](LICENSE).
