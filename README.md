# Claude Account Switcher

Switch between Claude Code accounts without losing any account's credentials — from the
command line, or from a system-tray icon. Linux and Windows.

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

| | Linux | Windows |
|---|---|---|
| OAuth access + refresh tokens | `~/.claude/.credentials.json` | `%USERPROFILE%\.claude\.credentials.json` |
| Cached identity (account UUID, email, org) | `~/.claude.json` → `userID`, `oauthAccount` | `%USERPROFILE%\.claude.json` → same keys |

Profiles are stored as `~/.claude/auth-profiles/<name>/{credentials.json,identity.json}` —
mode `700`/`600` on Linux, and on Windows an explicit ACL granting only you, SYSTEM and
Administrators. Same protection the live credentials file has, on both.

Only those two keys of `~/.claude.json` are ever written. That file also holds your project
history and MCP configuration, which is left untouched.

**macOS is not supported, and can't be by this design.** Claude Code stores credentials in
the encrypted Keychain there, not in a file, so there is nothing to snapshot.

## Requirements

**Linux** — `bash`, `jq`, and `/proc` for the running-session guard. For the tray: Python 3,
GTK 3, and AppIndicator3 bindings.

- Fedora: `dnf install jq python3-gobject libappindicator-gtk3`
- Debian/Ubuntu: `apt install jq python3-gi gir1.2-ayatanaappindicator3-0.1`

The tray speaks StatusNotifierItem, so it works on KDE Plasma out of the box. On GNOME it
needs an AppIndicator extension.

**Windows** — nothing. Windows PowerShell 5.1 ships with every supported version of
Windows, and the port uses only what it and Windows already provide: `ConvertFrom-Json`
instead of jq, `Win32_Process` instead of `/proc`, WinForms for the tray. Git for Windows
is needed only to run the test suite.

## Install

**Linux:**

```bash
git clone <this repo> Claude-account-switcher
cd Claude-account-switcher
./install.sh
```

`install.sh` symlinks `bin/claude-account` and `bin/claude-account-tray` into
`~/.local/bin` (override with `BINDIR=`), so `git pull` updates the installed tool with no
reinstall.

**Windows:**

```powershell
git clone <this repo> Claude-account-switcher
cd Claude-account-switcher
.\install.ps1
```

`install.ps1` writes `claude-account.cmd` and `claude-account-tray.cmd` shims into
`~\.local\bin` (override with `$env:CCA_BINDIR`) — shims rather than copies, so `git pull`
still updates the installed tool, and rather than symlinks, which on Windows need Developer
Mode or an elevated shell. The shims pass `-ExecutionPolicy Bypass`, so a Restricted
machine policy needs no changing.

Both installers add a launcher entry and an autostart entry for the tray; pass
`--no-autostart` / `-NoAutostart` to skip the latter. Nothing is installed system-wide and
nothing needs root or Administrator.

Remove everything with `./uninstall.sh` or `.\uninstall.ps1` — both deliberately leave your
saved profiles alone and tell you where they are.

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
| `sessions --diagnose` | *(Windows)* How every claude process was classified, and why. |

`use` flags: `--force-running`, `--force-unsaved`, `--force` (both), `--dry-run`.

Exit codes: `0` success, `1` error, `10` blocked because Claude Code is running, `11`
blocked because the active account has no profile.

Windows uses `bin/claude-account.ps1`, a separate implementation answering the same
contract — same store layout, same flags, same exit codes, same `--json` shapes. The test
suite drives either one, so the two cannot drift apart silently.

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
(measured on Linux: ~1.3s after an external change).

There are two trays — GTK/AppIndicator on Linux, WinForms `NotifyIcon` on Windows — but one
flow. The guard negotiation is the same function on both, tested against the same
scenarios, so a switch started from either tray asks you the same questions in the same
order. Both mark a profile whose stored token has been blanked, so a dead profile is visible
before you click it.

## Safety

Six guards, in the order you'll meet them:

1. **`/logout` is never called**, so no snapshot is invalidated server-side.
2. **Switching is refused while Claude Code is running.** A live session rewrites
   `~/.claude.json` when it exits and would undo the swap. IDE and VS Code extension
   sessions count. Override with `--force-running`.
3. **Switching away from an unsaved account is refused**, so a live login is never silently
   discarded. Override with `--force-unsaved`.
4. **Writes are atomic** — temp file in the same directory, `chmod 600`, then `rename`. A
   crash mid-switch leaves the previous file intact.
5. **A logged-out state is reported, not treated as an error.**
6. **A blanked credentials file never overwrites a good snapshot.** When a refresh fails,
   Claude Code empties `accessToken` and `refreshToken` in place, leaving the file present
   and parseable — so "the file exists" is not enough. `save` refuses that state, and `use`
   skips the outgoing snapshot rather than storing it, because switching away from a dead
   session is exactly when you need it to work and must not cost you the profile you left.

Claude Code rotates its refresh token as you use it, so a snapshot taken weeks ago goes
stale. `use` therefore re-snapshots the outgoing account on every switch, keeping each
profile's tokens current.

Every overwrite of a profile's credentials keeps the previous generation beside it as
`credentials.prev.json`, so a wrong overwrite can be undone by hand. A profile whose stored
token has been blanked is listed as `(no token — re-save it)` and refused as a switch
target, rather than logging you out when you select it.

Two things are specific to Windows:

- **`~/.claude.json` is verified before it is replaced.** PowerShell's `ConvertTo-Json`
  defaults to a depth of 2 and does not stringify what it cannot reach — it substitutes
  `""`. Rewriting that file naively would erase your project history and MCP config
  silently. Every rewrite is re-read and compared key by key against the original first,
  and a switch that cannot be written safely is refused with both files untouched.
- **Guard 2's install paths are inferred, not measured.** The Linux patterns were verified
  on a real machine; the Windows ones come from the documented install locations. An
  unrecognized path means the guard silently passes, so run `claude-account sessions
  --diagnose` once with a session open to confirm it sees yours.

### When a restored snapshot is rejected

This has happened, so it is worth stating plainly rather than as a hypothetical. A snapshot
can be refused when you restore it, with:

```
Failed to authenticate: OAuth session expired and could not be refreshed
```

Claude Code rotates its refresh token as you work and the server invalidates the superseded
one, so a snapshot taken *before* a rotation can be rejected even with weeks left on its
nominal expiry — the observed case still had 27 days. No local check can predict this;
validity is server-side.

**Recovery costs nothing:** `/login` again, then `save <name> --force`. Nothing is lost,
because the tool never calls `/logout`.

**The habit that avoids it:** run `save <name> --force` before you `/login` elsewhere, or
leave an account with `use` — which re-snapshots on the way out — rather than `/login`,
which bypasses the tool entirely. A snapshot is only as fresh as the last time the tool saw
that account.

## Tests

```bash
./run-tests.sh      # Linux
.\run-tests.ps1     # Windows
```

`tests/claude-account.test.sh` is the contract, not a bash test: it drives whichever CLI
`SCRIPT` points at, dispatching a `.ps1` through PowerShell automatically. 99 assertions,
all of them run against both implementations. Each tray gets its own headless suite of
matching scenarios — 49 on Linux — mirroring each other scenario for scenario.

Everything sandboxes through `CCA_CONFIG_DIR` and `CCA_IDENTITY_FILE` pointed at a temp
directory, so your real login is never touched; a handful of read-only checks run against
the real config and assert it is byte-identical afterward, and skip where there is no login
to read.

Both tray suites are headless. The switch flow is a pure function taking a CLI and a UI
object, so a stubbed CLI that records argv verifies every guard-negotiation path with no
display and no tray — including that nothing mutates until every guard is satisfied. The
Windows one dot-sources the tray without ever loading WinForms.

Guard 2 is tested against a process spawned at a real install path, rather than whatever
session the developer happened to have open, so it runs unattended. CI runs the Linux
suites on `ubuntu-latest` and the Windows ones on `windows-latest` under PowerShell 5.1 —
the version that ships with Windows.

## Notes

- **WSL is Linux.** Install the bash version inside your WSL distribution and everything
  works as documented. But WSL and native Windows have different home directories, so they
  keep entirely separate profile stores and never share profiles — installing on both means
  saving each account twice, once on each side.
- On Windows the tray is launched through `powershell.exe -WindowStyle Hidden`, which
  briefly flashes a console window at login. PowerShell has no windowless host the way
  Python has `pythonw`.
- Switch dialogs open without a parent window, so on Wayland they can appear behind other
  windows. If a click seems to do nothing, look for a hidden dialog.
- Detecting a running Claude Code CLI is harder than it looks, and the naive approaches all
  fail: `pgrep -f claude` matches the unrelated Claude Desktop app, a path pattern matches
  the checking process's own command line, and the native installer names its binary after
  the version (`2.1.233`) rather than `claude` — while the VS Code extension ships its own
  copy elsewhere. The check resolves `/proc/<pid>/exe` and skips its own PID. Windows is
  worse: there the Desktop app's binary is *also* `claude.exe`, so only the path tells them
  apart, and `tasklist` reports no paths at all — hence `Win32_Process.ExecutablePath`. See
  [docs/design.md](docs/design.md).

## License

MIT — see [LICENSE](LICENSE).
