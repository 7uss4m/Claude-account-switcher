#!/usr/bin/env bash
# Tests for bin/claude-account
#
# Every test runs against a throwaway config root via CCA_CONFIG_DIR /
# CCA_IDENTITY_FILE, so the real login is never touched. The only tests that
# read the real config are explicitly marked read-only.
#
# This suite is the contract both implementations answer to. Set SCRIPT to test
# an installed copy, or to bin/claude-account.ps1 to test the Windows port --
# a .ps1 is dispatched through powershell/pwsh automatically. Everything below
# goes through argv, exit codes and files, so nothing here knows which language
# is on the other side.

set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="${SCRIPT:-$HERE/../bin/claude-account}"
PASS=0
FAIL=0
ROOT=""
WINDOWS=0
[ "${OS:-}" = "Windows_NT" ] && WINDOWS=1

# The PowerShell implementation needs an interpreter; the bash one is executed.
PS_HOST=""
case $SCRIPT in
  *.ps1)
    PS_HOST="${PS_HOST_OVERRIDE:-$(command -v powershell || command -v pwsh || true)}"
    [ -n "$PS_HOST" ] || { echo "FATAL: no powershell or pwsh found to run $SCRIPT"; exit 1; }
    ;;
esac

# ---------------------------------------------------------------- harness ----

ok()   { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ $# -gt 1 ] && printf '       %s\n' "$2"; }

check()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3] got [$2]"; fi; }
contains(){ case "$2" in *"$3"*) ok "$1";; *) bad "$1" "output lacked [$3]: $2";; esac; }

# Under Git Bash, bash and PowerShell disagree about paths: bash reads /tmp/x as
# the user's temp directory, PowerShell as C:\tmp\x. cygpath -m yields the one
# spelling both accept, C:/Users/.../Temp/x.
winpath() {
  if [ "$WINDOWS" -eq 1 ]; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

SCRIPT_ARG=$(winpath "$SCRIPT")

# Runs the tool, capturing combined output in $OUT and status in $RC.
run() {
  if [ -n "$PS_HOST" ]; then
    OUT=$("$PS_HOST" -NoProfile -File "$SCRIPT_ARG" "$@" 2>&1)
  else
    OUT=$("$SCRIPT" "$@" 2>&1)
  fi
  RC=$?
  return 0
}

setup() {
  ROOT=$(winpath "$(mktemp -d /tmp/cca-test.XXXXXX)")
  export CCA_CONFIG_DIR="$ROOT/.claude"
  export CCA_IDENTITY_FILE="$ROOT/.claude.json"
  mkdir -p "$CCA_CONFIG_DIR"
  login_as work
}

teardown() { stop_fake_cli; [ -n "$ROOT" ] && rm -rf "$ROOT"; }

# Fakes a logged-in account: writes an identity file carrying two extra
# top-level keys (projects, mcpServers) whose survival we assert later, plus a
# credentials file whose token is unique per account+call.
login_as() {
  local who=$1 nonce="${2:-1}"
  cat > "$CCA_IDENTITY_FILE" <<EOF
{
  "userID": "uid-$who",
  "oauthAccount": {
    "accountUuid": "uuid-$who",
    "emailAddress": "$who@example.com",
    "organizationUuid": "org-$who",
    "organizationName": "Org $who"
  },
  "projects": {
    "/some/path": {
      "history": ["keep me"],
      "deep": { "a": { "b": { "c": { "d": "bottom" } } } }
    }
  },
  "mcpServers": { "demo": { "command": "demo" } }
}
EOF
  printf '{"claudeAiOauth":{"accessToken":"at-%s-%s","refreshToken":"rt-%s-%s"}}\n' \
    "$who" "$nonce" "$who" "$nonce" > "$CCA_CONFIG_DIR/.credentials.json"
  chmod 600 "$CCA_CONFIG_DIR/.credentials.json"
}

if command -v sha256sum >/dev/null 2>&1; then
  sum() { sha256sum "$1" | cut -d' ' -f1; }
else
  sum() { shasum -a 256 "$1" | cut -d' ' -f1; }
fi

# "owner-only" when a path is protected as credentials must be, else what it
# actually is. Linux states that as a mode; Windows has no mode, so the
# equivalent claim is that no ACE opens the path to other accounts.
protected() {
  if [ "$WINDOWS" -eq 1 ]; then
    local acl
    acl=$(icacls "$(cygpath -w "$1")" 2>&1)
    case $acl in
      *'BUILTIN\Users'* | *Everyone* | *'Authenticated Users'*) printf 'world-readable' ;;
      *) printf 'owner-only' ;;
    esac
  else
    local mode
    mode=$(stat -c '%a' "$1")
    if [ "$mode" = "$2" ]; then printf 'owner-only'; else printf 'mode %s' "$mode"; fi
  fi
}

active(){ jq -r '.oauthAccount.accountUuid' "$CCA_IDENTITY_FILE"; }

# A process whose executable really does sit at a Claude Code install path.
#
# Guard 2 used to be tested against whatever live session the developer had
# open, which no CI runner has. Faking the process rather than the detection
# keeps the real /proc and Win32_Process code paths under test.
FAKE_PID=""
start_fake_cli() {
  local dir="$ROOT/.local/share/claude/versions"
  mkdir -p "$dir"
  if [ "$WINDOWS" -eq 1 ]; then
    cp "$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")/System32/ping.exe" "$dir/9.9.9.exe"
    "$dir/9.9.9.exe" -n 60 127.0.0.1 >/dev/null 2>&1 &
  else
    cp "$(command -v sleep)" "$dir/9.9.9"
    "$dir/9.9.9" 60 >/dev/null 2>&1 &
  fi
  FAKE_PID=$!
  sleep 1
}
stop_fake_cli() {
  [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null
  FAKE_PID=""
}

# ------------------------------------------------------------------ tests ----

if [ -n "$PS_HOST" ]; then
  [ -f "$SCRIPT" ] || { echo "FATAL: $SCRIPT missing"; exit 1; }
  echo "driving $SCRIPT via $PS_HOST"
else
  [ -x "$SCRIPT" ] || { echo "FATAL: $SCRIPT missing or not executable"; exit 1; }
fi

echo "save"
setup
run save work
check "exits 0"                     "$RC" 0
check "credentials snapshotted"     "$(sum "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json")" "$(sum "$CCA_CONFIG_DIR/.credentials.json")"
check "identity captured"           "$(jq -r '.oauthAccount.accountUuid' "$CCA_CONFIG_DIR/auth-profiles/work/identity.json")" "uuid-work"
check "userID captured"             "$(jq -r '.userID' "$CCA_CONFIG_DIR/auth-profiles/work/identity.json")" "uid-work"
check "store dir is owner-only"     "$(protected "$CCA_CONFIG_DIR/auth-profiles" 700)" "owner-only"
check "credentials copy owner-only" "$(protected "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json" 600)" "owner-only"

run save work
check "refuses overwrite"           "$RC" 1
contains "overwrite msg names --force" "$OUT" "--force"
run save work --force
check "--force allows overwrite"    "$RC" 0

echo
echo "list / current"
run list
contains "list marks active"        "$OUT" "* work"
contains "list shows email"         "$OUT" "work@example.com"
run current
check "current exits 0"             "$RC" 0
contains "current shows email"      "$OUT" "work@example.com"
contains "current names profile"    "$OUT" "work"

echo
echo "machine-readable surface (consumed by the tray)"
run list --json
check "list --json exits 0"         "$RC" 0
check "list --json is valid json"   "$(printf '%s' "$OUT" | jq -e . >/dev/null 2>&1 && echo ok)" "ok"
check "list --json active"          "$(printf '%s' "$OUT" | jq -r '.active')" "work"
check "list --json profile count"   "$(printf '%s' "$OUT" | jq -r '.profiles | length')" "1"
check "list --json email"           "$(printf '%s' "$OUT" | jq -r '.profiles[0].email')" "work@example.com"
check "list --json active flag"     "$(printf '%s' "$OUT" | jq -r '.profiles[0].active')" "true"
run current --json
check "current --json profile"      "$(printf '%s' "$OUT" | jq -r '.profile')" "work"
check "current --json logged_out"   "$(printf '%s' "$OUT" | jq -r '.logged_out')" "false"
check "current --json uuid"         "$(printf '%s' "$OUT" | jq -r '.uuid')" "uuid-work"
run sessions --json
check "sessions --json exits 0"     "$RC" 0
check "sessions --json count is int" "$(printf '%s' "$OUT" | jq -r '.count | type')" "number"
check "sessions count matches pids" "$(printf '%s' "$OUT" | jq -r '.count == (.pids | length)')" "true"
run list --bogus
check "list rejects bad flag"       "$RC" 1

echo
echo "guard 3: unsaved account"
login_as personal                    # logged in as an account with no profile
run current
contains "current flags unsaved"    "$OUT" "unsaved"
run current --json
check "current --json null profile" "$(printf '%s' "$OUT" | jq -r '.profile')" "null"
run list --json
check "list --json null active"     "$(printf '%s' "$OUT" | jq -r '.active')" "null"
run use work --force-running
check "refuses to discard unsaved"  "$RC" 11
contains "refusal names save"       "$OUT" "save"
check "identity untouched"          "$(active)" "uuid-personal"

echo
echo "guard 2: running CLI"
run save personal
check "personal saved"              "$RC" 0
start_fake_cli                       # a process at a real install path
run sessions --json
check "detection finds the session" "$(printf '%s' "$OUT" | jq -r '.count > 0')" "true"
run use work                         # no --force-running
check "refuses while CLI runs"       "$RC" 10
contains "refusal mentions running"  "$OUT" "running"
contains "refusal mentions IDE"      "$OUT" "IDE"
check "identity untouched"           "$(active)" "uuid-personal"

echo
echo "dry-run"
before_id=$(sum "$CCA_IDENTITY_FILE"); before_cr=$(sum "$CCA_CONFIG_DIR/.credentials.json")
run use work --force-running --dry-run
check "dry-run exits 0"             "$RC" 0
check "dry-run left identity"       "$(sum "$CCA_IDENTITY_FILE")" "$before_id"
check "dry-run left credentials"    "$(sum "$CCA_CONFIG_DIR/.credentials.json")" "$before_cr"
contains "dry-run reports cli count" "$OUT" "CLI process"
stop_fake_cli

echo
echo "use: the actual switch"
login_as personal 2                  # token rotated since `save personal`
rotated=$(sum "$CCA_CONFIG_DIR/.credentials.json")
run use work --force-running
check "switch exits 0"              "$RC" 0
check "now active: work"            "$(active)" "uuid-work"
check "userID swapped too"          "$(jq -r '.userID' "$CCA_IDENTITY_FILE")" "uid-work"
check "credentials restored"        "$(sum "$CCA_CONFIG_DIR/.credentials.json")" "$(sum "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json")"
check "restored creds owner-only"   "$(protected "$CCA_CONFIG_DIR/.credentials.json" 600)" "owner-only"
check "outgoing auto-snapshotted"   "$(sum "$CCA_CONFIG_DIR/auth-profiles/personal/credentials.json")" "$rotated"
check "other keys preserved"        "$(jq -r '.projects."/some/path".history[0]' "$CCA_IDENTITY_FILE")" "keep me"
# Deeply nested keys survive the rewrite. PowerShell's ConvertTo-Json defaults
# to -Depth 2 and replaces anything below it with "", so this is where silent
# destruction of project history and MCP config would show up.
check "deep nesting preserved"      "$(jq -r '.projects."/some/path".deep.a.b.c.d' "$CCA_IDENTITY_FILE")" "bottom"
check "mcpServers preserved"        "$(jq -r '.mcpServers.demo.command' "$CCA_IDENTITY_FILE")" "demo"
check "no temp files left"          "$(find "$CCA_CONFIG_DIR" -name '*.tmp*' | wc -l)" "0"

run use work --force-running
check "re-use is a no-op"           "$RC" 0
contains "no-op says already"       "$OUT" "already"

echo
echo "validation"
run use ../../evil --force-running
check "rejects path traversal"      "$RC" 1
run save ..
check "rejects .. as a name"        "$RC" 1
run use nonesuch --force-running
check "rejects unknown profile"     "$RC" 1

echo
echo "logged out"
rm -f "$CCA_CONFIG_DIR/.credentials.json"
run current
check "current survives logged out" "$RC" 0
contains "current says logged out"  "$OUT" "logged out"
run save somename
check "save fails when logged out"  "$RC" 1

echo
echo "rm"
run rm personal --yes
check "rm exits 0"                  "$RC" 0
check "profile gone"                "$([ -d "$CCA_CONFIG_DIR/auth-profiles/personal" ] && echo yes || echo no)" "no"

echo
echo "a multi-megabyte identity file still switches"
teardown
setup
run save work
login_as personal
run save personal
# ~/.claude.json grows with project history and pasted content; several MB is
# ordinary for a heavy user. Windows PowerShell 5.1 parses JSON through
# JavaScriptSerializer, whose input ceiling PowerShell 7 does not share, so a
# small fixture cannot tell us whether the port works on a real config.
head -c 4000000 /dev/urandom | base64 | tr -d '\n' | head -c 3000000 > "$ROOT/blob.txt"
jq --rawfile blob "$ROOT/blob.txt" '.projects."/big" = {history: [$blob]}' "$CCA_IDENTITY_FILE" > "$ROOT/big.json"
mv "$ROOT/big.json" "$CCA_IDENTITY_FILE"
run use work --force-running
check "big-file switch exits 0"      "$RC" 0
check "big-file switch took effect"  "$(active)" "uuid-work"
check "3MB value survived intact"    "$(jq -r '.projects."/big".history[0] | length' "$CCA_IDENTITY_FILE")" "3000000"

echo
echo "an unrewritable identity file is refused, not truncated"
teardown
setup
run save work
login_as personal
run save personal
# 110 nested objects: past the depth PowerShell's ConvertTo-Json will serialize,
# and it does not stringify what it cannot reach -- it substitutes "". Either
# implementation may succeed or refuse here; neither may destroy the file.
#
# The depth is bounded on both sides: over 100 to exceed the port's ceiling,
# under jq's own parse limit so the fixture can be built and inspected at all.
jq -n 'reduce range(0;110) as $i ("bottom"; {a: .})' > "$ROOT/deep.json"
if jq -e . "$ROOT/deep.json" >/dev/null 2>&1; then
  jq --slurpfile deep "$ROOT/deep.json" '. + {deepkey: $deep[0]}' "$CCA_IDENTITY_FILE" > "$ROOT/id.json"
  mv "$ROOT/id.json" "$CCA_IDENTITY_FILE"
  deep_id=$(sum "$CCA_IDENTITY_FILE"); deep_cr=$(sum "$CCA_CONFIG_DIR/.credentials.json")
  run use work --force-running
  check "deep value survived"         "$(jq -r '[.deepkey | .. | strings] | map(select(. == "bottom")) | length' "$CCA_IDENTITY_FILE")" "1"
  check "identity still parses"       "$(jq -e . "$CCA_IDENTITY_FILE" >/dev/null 2>&1 && echo ok)" "ok"
  check "no temp files left behind"   "$(find "$CCA_CONFIG_DIR" "$ROOT" -name '*.tmp*' | wc -l)" "0"
  # Whichever way it went, the two files must agree. A refusal that had already
  # swapped the credentials would leave one account's tokens beside the other's
  # identity -- a state neither /login nor another switch expects.
  if [ "$RC" -eq 0 ]; then
    check "switch completed cleanly"  "$(active)" "uuid-work"
    check "credentials match identity" "$(sum "$CCA_CONFIG_DIR/.credentials.json")" "$(sum "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json")"
  else
    check "refusal left identity"     "$(sum "$CCA_IDENTITY_FILE")" "$deep_id"
    check "refusal left credentials"  "$(sum "$CCA_CONFIG_DIR/.credentials.json")" "$deep_cr"
  fi
else
  echo "  skipped  this jq cannot parse a 110-deep fixture"
fi


echo
echo "a blanked credentials file must never overwrite a good snapshot"
teardown
setup
# Claude Code's state after a refresh it could not complete: the tokens are
# emptied and expiresAt zeroed, but the surrounding metadata is left intact.
# Copying that over a working profile is how a real snapshot was destroyed on
# 2026-08-19, so "the file exists" is not a sufficient check.
blank_credentials() {
  cat > "$CCA_CONFIG_DIR/.credentials.json" <<'EOF'
{"claudeAiOauth":{"accessToken":"","refreshToken":"","expiresAt":0,
"refreshTokenExpiresAt":1789477059690,"scopes":["user:inference"],
"subscriptionType":"team"}}
EOF
  chmod 600 "$CCA_CONFIG_DIR/.credentials.json"
}

run save work
good_work=$(sum "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json")
login_as personal
run save personal
good_personal=$(sum "$CCA_CONFIG_DIR/auth-profiles/personal/credentials.json")

blank_credentials                    # the refresh fails while 'personal' is live
run save brandnew
check "save refuses blanked creds"   "$RC" 1
contains "says no usable token"      "$OUT" "no usable token"
check "no profile created"           "$([ -d "$CCA_CONFIG_DIR/auth-profiles/brandnew" ] && echo yes || echo no)" "no"

run save personal --force
check "save --force also refuses"    "$RC" 1
check "existing profile untouched"   "$(sum "$CCA_CONFIG_DIR/auth-profiles/personal/credentials.json")" "$good_personal"

# The point of the fix: escaping a dead session must still work, and must not
# take the outgoing profile down with it.
run use work --force-running
check "switch still succeeds"        "$RC" 0
contains "warns about the skip"      "$OUT" "no usable token"
contains "names what it left alone"  "$OUT" "unchanged"
check "outgoing profile intact"      "$(sum "$CCA_CONFIG_DIR/auth-profiles/personal/credentials.json")" "$good_personal"
check "switch actually happened"     "$(active)" "uuid-work"
check "live creds are work's"        "$(sum "$CCA_CONFIG_DIR/.credentials.json")" "$good_work"

echo
echo "a dead profile is visible, and refused as a target"
teardown
setup
run save work
login_as personal
run save personal
# Blank the *stored* profile, the state 'abd' was left in.
jq '.claudeAiOauth.accessToken = "" | .claudeAiOauth.refreshToken = "" | .claudeAiOauth.expiresAt = 0' \
  "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json" > "$ROOT/dead.json"
mv "$ROOT/dead.json" "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json"

run list
contains "list marks the dead one"   "$OUT" "no token"
run list --json
check "json flags unusable"          "$(printf '%s' "$OUT" | jq -r '.profiles[] | select(.name == "work") | .usable')" "false"
check "json keeps healthy usable"    "$(printf '%s' "$OUT" | jq -r '.profiles[] | select(.name == "personal") | .usable')" "true"

before_id=$(sum "$CCA_IDENTITY_FILE"); before_cr=$(sum "$CCA_CONFIG_DIR/.credentials.json")
run use work --force-running
check "refuses a dead target"        "$RC" 1
contains "explains how to fix it"    "$OUT" "save work --force"
check "identity untouched"           "$(sum "$CCA_IDENTITY_FILE")" "$before_id"
check "credentials untouched"        "$(sum "$CCA_CONFIG_DIR/.credentials.json")" "$before_cr"
run use work --force-running --dry-run
check "dry-run refuses it too"       "$RC" 1

echo
echo "one previous generation is kept when a profile is overwritten"
teardown
setup
run save work
gen1=$(sum "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json")
login_as work 2                      # Claude Code rotated the token
run save work --force
check "overwrite exits 0"            "$RC" 0
check "previous generation kept"     "$(sum "$CCA_CONFIG_DIR/auth-profiles/work/credentials.prev.json")" "$gen1"
check "prev generation owner-only"   "$(protected "$CCA_CONFIG_DIR/auth-profiles/work/credentials.prev.json" 600)" "owner-only"
run list --json
check "prev is not itself a profile" "$(printf '%s' "$OUT" | jq -r '.profiles | length')" "1"

login_as personal
run save personal
gen_p=$(sum "$CCA_CONFIG_DIR/auth-profiles/personal/credentials.json")
login_as personal 3
run use work --force-running
check "auto-snapshot kept a prev"    "$(sum "$CCA_CONFIG_DIR/auth-profiles/personal/credentials.prev.json")" "$gen_p"

teardown

echo
echo "read-only against the real config"
unset CCA_CONFIG_DIR CCA_IDENTITY_FILE
if [ -f "$HOME/.claude.json" ]; then
  real_before=$(sum "$HOME/.claude.json")
  run current
  check "real current exits 0"        "$RC" 0
  contains "real current shows email" "$OUT" "@"
  run list
  check "real list exits 0"           "$RC" 0
  check "real config unmodified"      "$(sum "$HOME/.claude.json")" "$real_before"
else
  # No login on this machine (a CI runner, or a fresh install). There is nothing
  # to assert about leaving it alone, so this is a skip rather than a failure.
  echo "  skipped  no $HOME/.claude.json on this machine"
fi

echo
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
