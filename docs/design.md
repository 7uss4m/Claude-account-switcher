# claude-account — Claude Code account switcher

**Date:** 2026-08-17
**Status:** Approved, not yet implemented
**Verified against:** Claude Code 2.1.233, Fedora Linux 44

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

## Out of scope

No `CLAUDE_CONFIG_DIR` handling, no automated login flow, no TUI, no encryption of the
stored profiles (they sit at mode `600` under an already-`600` config directory, the same
protection the live credentials file has).

The tray deliberately cannot log in — adding an account means `/login` in a terminal, then
`Save current account…`. It also never kills running sessions; quitting them stays the
user's decision.

## Consequence to document in usage

After `use`, Claude Code must be restarted. A running session has already loaded its
credentials and is unaffected by the swap.
