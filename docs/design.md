# claude-account — Claude Code account switcher

**Date:** 2026-08-17
**Status:** Implemented
**Verified against:** Claude Code 2.1.233, Fedora Linux 44

A Windows port followed; its design is a section of its own near the end of this document.

## Problem

Claude Code has no account switcher. `/login` overwrites the stored credentials in
place, so logging in as a second account discards the first one's tokens and forces a
re-login to get back. `/logout` is worse: it can revoke the session server-side, which
invalidates any copy of those credentials.

The goal is to switch between accounts freely, with every account's credentials
preserved on disk and reusable.

## What holds a Claude Code login

Two locations, both confirmed on 2.1.233:

| Path | Role |
|---|---|
| `~/.claude/.credentials.json` | OAuth tokens (access + refresh). Mode `600`. |
| `~/.claude.json` → `userID`, `oauthAccount` | Cached identity: `accountUuid`, `emailAddress`, `organizationUuid`, `seatTier`, org name/role. |

Nothing else under `~/.claude/` is auth-related. `~/.claude.json` also holds project
history and MCP config, so only those two keys may be touched — never the whole file.

## Approach

Swap those files in place. A single `~/.claude` keeps skills, hooks, memory, and
`bin/notify` shared and untouched; the price is restarting Claude Code after a switch,
and no two accounts being active at the same instant.

Rejected: per-account `CLAUDE_CONFIG_DIR` directories. Both accounts stay logged in
simultaneously, but skills/hooks/memory have to be symlinked into each directory and
drift over time.

## Design

### Shape

One bash script, `bin/claude-account`: `#!/usr/bin/env bash`, `set -euo pipefail`, `-h`
usage. Sole dependency is `jq`.

`install.sh` symlinks it into `~/.local/bin` so it is callable by name and a `git pull`
updates the installed copy. It was originally developed at `~/.claude/bin/claude-account`,
alongside the author's other personal scripts, which is why earlier notes refer to that
path.

### Store layout

```
~/.claude/auth-profiles/          (mode 700)
├── work/
│   ├── credentials.json          (mode 600) verbatim copy of ~/.claude/.credentials.json
│   └── identity.json             (mode 600) {userID, oauthAccount} from ~/.claude.json
└── personal/
    ├── credentials.json
    └── identity.json
```

Profile names are restricted to `[A-Za-z0-9._-]+` so a name can never escape the store
directory via path traversal.

### Commands

| Command | Behavior |
|---|---|
| `save <name> [--force]` | Snapshot the live account into the store. Refuses to overwrite an existing profile without `--force`. |
| `list` | Every profile, `*` marking the active one, with email and organization name. |
| `current` | The active account's email and organization, plus which profile it matches (or that it is unsaved). |
| `use <name> [--force-running] [--force-unsaved] [--force] [--dry-run]` | Auto-snapshot the outgoing account, then restore `<name>`. Naming the already-active profile is a no-op that reports so and exits `0`. |
| `rm <name> [--yes]` | Delete a profile after confirmation. |

### Identity matching

The active account is identified by comparing `oauthAccount.accountUuid` in
`~/.claude.json` against each profile's `identity.json`. That one mechanism drives
`list`'s `*` marker, `current`, and the auto-snapshot performed by `use`.

The auto-snapshot on `use` refreshes **the profile whose `accountUuid` matches the active
account** — the profile the user is switching away from. Guard 3 guarantees such a
profile exists, so the destination name is never ambiguous. This keeps a profile's stored
tokens current, since Claude Code rotates the refresh token during normal use and a stale
snapshot would eventually stop working.

### Guards

These are the reason the tool exists rather than a pair of `cp` commands.

1. **Never call `/logout`.** All operations are local file copies, so no refresh token
   is revoked server-side and every snapshot stays usable.
2. **Refuse to switch while the Claude Code CLI is running.** The CLI rewrites
   `~/.claude.json` on exit and would clobber a swap performed underneath it.
   `--force-running` overrides. Detection is specified below — the obvious approaches all
   fail.
3. **Refuse to switch away from an unsaved account.** If the active `accountUuid`
   matches no stored profile, `use` aborts and instructs the user to `save` it first, so
   a live login can never be silently discarded. `--force-unsaved` overrides.
4. **Atomic writes.** Write `<file>.tmp` in the same directory, `chmod 600`, then `mv`
   into place. A crash mid-switch leaves the previous file intact.
5. **A logged-out state is normal.** A missing `.credentials.json` is reported, not
   treated as an error.
6. **Never write a blanked token over a good snapshot.** A credentials file that exists
   and parses can still hold empty tokens — the state Claude Code leaves after a failed
   refresh. `save` refuses it, `use` skips the outgoing snapshot rather than storing it,
   and a profile already holding a blank token is refused as a switch target. See the
   postmortem near the end. Unconditional, no override.

The two overrides are separate flags — `--force-running` and `--force-unsaved` — because
guard 2 fires during nearly every test run (a live CLI session is the normal development
condition), and a single combined flag would make guard 3 untestable. `--force` is
shorthand for both. Guards 1, 4, and 5 are unconditional and have no override.

### Detecting a running CLI (guard 2)

Measured on this machine, 2026-08-17. Three approaches fail:

- **`pgrep -f` on a path substring** matches the tool's own shell, because the pattern
  appears in its own command line. Self-matching makes it useless.
- **`pgrep -f claude`** matches the Claude Desktop app and its crashpad handler — 15
  processes here, none of them the CLI.
- **A single install path** is wrong because the CLI ships from at least two locations:
  `~/.local/share/claude/versions/<version>` (native installer, invoked through the
  `~/.local/bin/claude` symlink) and
  `~/.vscode/extensions/anthropic.claude-code-<version>-<platform>/resources/native-binary/claude`
  (VS Code extension). A basename check also fails: the native installer's binary is named
  for its version (`2.1.233`), not `claude`.

The check therefore resolves `/proc/<pid>/exe` for every process and matches the resolved
target against a small pattern list, excluding Claude Desktop:

```
match:   \.local/share/claude/versions/
         anthropic\.claude-code[^/]*/resources/native-binary/claude$
exclude: claude-desktop
```

Reading `/proc/<pid>/exe` sidesteps self-matching entirely, since the tool's own
executable is `bash`. `readlink` failing on other users' processes filters them out for
free.

The refusal message lists the PIDs it found and states that **VS Code / IDE-extension
sessions count as running CLIs** — the case the user is most likely to hit, since the
extension keeps several processes alive per window.

Because that pattern list encodes an external detail that can change, an unrecognized new
install location degrades to "no CLI running", i.e. the guard silently passes. The
`--dry-run` output therefore prints the number of CLI processes detected, so the user can
sanity-check the guard rather than trust it blindly.

### Error handling

Every failure exits non-zero with a single line on stderr. Preflight checks: `jq` on
`PATH`; `~/.claude.json` exists and parses as JSON; for `use`, the named profile exists
and contains both files.

### Testability

`~/.claude.json` is a **sibling** of `~/.claude/`, not a file inside it, so one root
variable cannot redirect both paths — tests would still write to the real identity file.
The script therefore takes two independent overrides:

| Variable | Default |
|---|---|
| `CCA_CONFIG_DIR` | `$HOME/.claude` |
| `CCA_IDENTITY_FILE` | `$HOME/.claude.json` |

Setting both at a throwaway location exercises the entire tool against fake credentials
with no risk to the real login. `use --dry-run` prints the planned operations, and the
count of detected CLI processes, without touching anything.

Verification plan — every `use` case runs with `--force-running`, since a live CLI session
is present during development:

- Round trip against a temp config: `save` then `use` yields byte-identical files
  (compare checksums).
- Switching between two fake profiles swaps both the credentials and the identity keys,
  and leaves every other key in the identity file unchanged (diff the remaining keys).
- `use` on an unsaved active account is refused — verified **without**
  `--force-unsaved`, which is only possible because the two overrides are separate.
- Guard 2 fires on the real machine while VS Code sessions are open, and its message
  lists their PIDs.
- `--dry-run` mutates nothing (checksums unchanged before and after).
- Path traversal: a profile name like `../../evil` is rejected.
- Read-only `current` and `list` against the real config.

## Tray front-end

`bin/claude-account-tray` — a StatusNotifierItem tray icon for fast switching, Python 3 +
GObject + AppIndicator3. `install.sh` generates the autostart and launcher entries from
`share/claude-account-tray.desktop.in`, substituting the installed executable path.

It owns no credential logic. Every operation shells out to `claude-account`, so the CLI's
test suite still covers everything dangerous. To avoid parsing human-readable columns, the
CLI gained a machine-readable surface for it: `list --json`, `current --json`,
`sessions --json`, and distinct exit codes (`10` = blocked by a running CLI, `11` = active
account unsaved) so the tray can tell the two guards apart without matching message text.

### Menu

Header (disabled) showing the active account, `— unsaved` when no profile matches; a radio
item per profile with the active one checked; `Save current account…`; `Refresh`; `Quit`.
With an empty store the profile section becomes a single actionable
`No profiles yet — save the current account`.

### Switch flow

`resolve_switch(cli, name, ui)` is a pure function: it probes with `use --dry-run` in a
loop, negotiating each guard through a `ui` object, and only runs the real `use` once every
guard is satisfied. Nothing mutates during negotiation. Guard 2 offers *Switch anyway*
(stating that a live session may undo the switch when it exits); guard 3 offers *Save
first* / *Discard it* / *Cancel*.

Separating `resolve_switch` from its GTK `ui` is what makes the flow testable without a
display — `tests/claude-account-tray.test.py` drives it with a stubbed CLI that records
argv, asserting the exact call sequence for all nine paths.

### Three implementation hazards

1. `Gtk.RadioMenuItem.set_active()` emits `activate`, so a menu rebuild would fire a
   spurious switch. All items are created and their states set **before** any handler is
   connected, and `on_pick` additionally ignores calls during a rebuild or on an item that
   is not active.
2. Autostart plus a manual launch would give two icons. `Gtk.Application` with
   application-id `org.claude.AccountTray` makes a second launch re-activate the first and
   exit.
3. Live sessions rewrite `~/.claude.json` constantly, so the `Gio.FileMonitor` rebuild is
   debounced by 1s. Measured self-update latency after an external switch: 1.26s.

### Self-matching is a recurring trap here

Three separate times, a check for "is something claude-related running" matched the
checking process itself: `pgrep -f` on an install path, `pgrep -af claude` (which also
matches Claude Desktop), and a `pkill -f` that killed its own shell. Any such check must
resolve `/proc/<pid>/exe` and skip its own PID.

## Windows port

**Date:** 2026-08-17
**Status:** Implemented; verified under PowerShell 7 on Linux and in CI, not yet run on a
real Windows machine.

Windows keeps both auth files as plain files at the same relative paths —
`%USERPROFILE%\.claude\.credentials.json` and `%USERPROFILE%\.claude.json` — so the premise
holds unchanged. macOS does not follow: credentials live in the encrypted Keychain there,
and no file-swap can reach them. The port is Windows-only, deliberately.

### Shape

`bin/claude-account.ps1` is a second implementation, not a shim. It answers the same
contract — store layout, flags, exit codes `10`/`11`, `--json` shapes — so the tray and the
test suite treat the two interchangeably.

Three alternatives were rejected:

- **One Python CLI for both platforms** removes the duplicated credential logic, which is
  the real cost here. But Windows ships no Python, so users would install a runtime to
  switch accounts, and it would mean rewriting 400 lines of working, tested credential code
  with no Windows machine to check it on.
- **Git Bash only** looks cheapest and is weakest: MSYS `/proc` lists only MSYS processes,
  so guard 2 cannot see `claude.exe` and must call PowerShell anyway; it needs `jq`
  installed; and it leaves PowerShell and CMD — the default install — unsupported.
- **WSL only** is free but manages the WSL-side login, not a native install.

Windows PowerShell 5.1 is the floor, since it ships with every supported Windows: no
ternaries, no `??`, no `-AsHashtable`, no `$IsWindows`. The non-Windows branches in the
script exist so the contract suite can drive it under `pwsh` on Linux, which is what made
the port verifiable before any Windows machine touched it.

### Duplication is contained by the suite, not by discipline

`tests/claude-account.test.sh` became the contract both implementations answer to: it
dispatches a `.ps1` through PowerShell, states owner-only access as a mode on Linux and an
ACL check on Windows, and skips the real-config section where there is no login. Everything
it asserts goes through argv, exit codes and files, so it never knows which language is on
the other side. Two implementations that answer one suite cannot drift silently.

Guard 2 is now tested against a process spawned at a real install path rather than against
whatever session the developer had open — the old test only passed on a machine that
happened to be running Claude Code, which no CI runner is.

### Four things PowerShell gets wrong that would have shipped

Each was measured, not assumed:

1. **`ConvertTo-Json` defaults to `-Depth 2`, and past that depth substitutes `""`** rather
   than stringifying. `~/.claude.json` nests project history and MCP config well past 2, so
   a naive rewrite is silent destruction, not a visible bug. Writes use `-Depth 100` and
   capture `-WarningVariable`: if the serializer reports truncation, the write is refused.
2. **`[System.IO.File]::Replace(src, dst, $null)` throws**, because `$null` marshals to an
   empty string; `[NullString]::Value` is required. It is the only real atomic replace
   available — `Move-Item -Force` is delete-then-copy.
3. **`Set-Content -Encoding UTF8` emits a BOM on 5.1**, which makes the file unreadable to
   strict JSON parsers. Writes go through `UTF8Encoding($false)`.
4. **PowerShell wraps anything thrown inside a `ScriptMethod`** in a
   `MethodInvocationException`, so the tray's `catch [CliError]` never fired: a failing CLI
   would have taken the tray down instead of opening an error dialog. Handlers unwrap
   through `Get-CliErrorMessage` and rethrow what they do not recognize.

### An ordering bug the Linux implementation could not expose

`use` copied the credentials and *then* rewrote the identity file. Since `jq` cannot fail
that write, the bash implementation never reached the bad state. The port can: a refused
rewrite would have left one account's tokens beside the other's identity — worse than not
switching at all. The new identity contents are now built and validated before any file is
touched, and the suite asserts that a refused switch leaves both files byte-identical.

### Guard 2 on Windows, and what is not known about it

`Win32_Process.ExecutablePath` is the counterpart of `/proc/<pid>/exe`. `tasklist` reports
only image names, and the name is useless twice over: the native installer names its binary
after the version, and the Desktop app is *also* `claude.exe`, so only the path separates
them.

The matched paths are **inferred from the documented install locations, not measured** —
the standard this document sets everywhere else. The failure mode is the dangerous
direction: an unrecognized path degrades to "no CLI running", so the guard silently passes.
`sessions --diagnose` therefore prints every process whose path mentions claude and how each
was classified, so a user can check the guard in one command rather than trust it. This is
the one part of the port that needs a real machine to confirm.

### Permissions

`chmod 700`/`600` becomes an explicit `icacls` tightening: inheritance broken, access
granted only to the owner, SYSTEM and Administrators, by well-known SID rather than by name
because group names are localized. Relying on inherited profile ACLs would give roughly the
same protection but nothing assertable; an explicit ACL is testable, and the suite tests it.

### Tray

`bin/claude-account-tray.ps1` is a WinForms `NotifyIcon`, and owns no credential logic
either. `Resolve-Switch` is the same guard negotiation as `resolve_switch`, driven through
the same thirteen scenarios in `tests/claude-account-tray.test.ps1` — 41 assertions on each
side, so the two trays are known to ask the same questions in the same order.

Two of the GTK hazards invert on Windows:

- Setting `ToolStripMenuItem.Checked` raises no click event, so the spurious-switch hazard
  that forced the GTK build-then-connect ordering does not exist here.
- `FileSystemWatcher` fires on a threadpool thread rather than the UI thread, so the handler
  only stamps a time and a UI-thread timer performs the rebuild. Same 1s debounce, no
  cross-thread control access.

Single-instance is a named mutex rather than `Gtk.Application`'s application-id. WinForms is
loaded lazily inside the UI functions, never at file scope, so the tests can dot-source the
tray on a machine with no display and no WinForms at all.

### Install

Symlinks need Developer Mode or elevation on Windows, so `install.ps1` writes `.cmd` shims
instead — which preserves the property the symlinks existed for, that `git pull` updates the
installed tool. The shims carry `-ExecutionPolicy Bypass`, so a Restricted machine policy
does not have to be changed. Autostart is a Startup-folder shortcut; the default `BINDIR` is
`~\.local\bin`, which Claude Code's own native installer already puts on PATH.

### Verification

Everything except the Windows-only surface was verified before shipping, by running the
contract suite against the port under `pwsh` in a container: 68 of the 72 assertions, the
other four needing a real login. `Win32_Process`, `icacls`, the `.cmd` shims and 5.1 itself
are exercised first by CI on `windows-latest`.

Two things CI cannot establish, which need a real machine: that guard 2's install paths
match a real Claude Code install, and that the tray renders and behaves correctly. Both are
first-run checks for whoever installs it, and `sessions --diagnose` exists to make the first
one a single command.

## Postmortem: a destroyed snapshot (2026-08-19)

A restored snapshot was rejected with *"OAuth session expired and could not be refreshed"*.
The account had been left via `/login` rather than `use`, so nothing captured the refresh
token Claude Code rotated to in the meantime; the stored one had been superseded and was
refused server-side, though its `refreshTokenExpiresAt` still had 27 days left. That part is
not a defect in this tool — a snapshot is only as fresh as the last time the tool saw the
account — but it is the cost of the design and belongs in the README, which now says so.

The defect was what happened next. On a failed refresh Claude Code rewrites the live
credentials with `accessToken` and `refreshToken` emptied and `expiresAt` zeroed, leaving
`scopes`, `subscriptionType` and `refreshTokenExpiresAt` intact. The next `use` auto-
snapshotted the outgoing account and copied that blanked file over a good profile. Both
write paths tested only that the credentials file *existed*.

That selective blanking is also what identified the cause: a byte copy cannot empty three
fields and preserve four, so the source file already looked that way. The copy was faithful;
the decision to copy was wrong.

Fixed by `has_usable_token` / `Test-UsableToken`, applied at three points — `save` refuses
to store a blanked token, `use` skips the outgoing snapshot instead of overwriting with one,
and a profile whose stored token is already blank is refused as a switch target so selecting
it cannot log you out. `list` and `current` surface the state in both human and `--json`
output, and every credential overwrite now keeps one previous generation as
`credentials.prev.json`. Nineteen assertions in the shared contract suite cover it, so both
implementations answer for it.

## Out of scope

No `CLAUDE_CONFIG_DIR` handling, no automated login flow, no TUI, no encryption of the
stored profiles (they sit at mode `600` under an already-`600` config directory, the same
protection the live credentials file has).

No macOS: credentials are in the Keychain there, which this design cannot reach. No shared
store between WSL and native Windows either — they have different home directories, so they
are simply two installations.

The tray deliberately cannot log in — adding an account means `/login` in a terminal, then
`Save current account…`. It also never kills running sessions; quitting them stays the
user's decision.

## Consequence to document in usage

After `use`, Claude Code must be restarted. A running session has already loaded its
credentials and is unaffected by the swap.
