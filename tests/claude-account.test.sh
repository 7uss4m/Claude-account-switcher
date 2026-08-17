#!/usr/bin/env bash
# Tests for bin/claude-account
#
# Every test runs against a throwaway config root via CCA_CONFIG_DIR /
# CCA_IDENTITY_FILE, so the real login is never touched. The only tests that
# read the real config are explicitly marked read-only.
#
# Set SCRIPT to test an installed copy instead of this repo's.

set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="${SCRIPT:-$HERE/../bin/claude-account}"
PASS=0
FAIL=0
ROOT=""

# ---------------------------------------------------------------- harness ----

ok()   { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ $# -gt 1 ] && printf '       %s\n' "$2"; }

check()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3] got [$2]"; fi; }
contains(){ case "$2" in *"$3"*) ok "$1";; *) bad "$1" "output lacked [$3]: $2";; esac; }

# Runs the tool, capturing combined output in $OUT and status in $RC.
run() { OUT=$("$SCRIPT" "$@" 2>&1); RC=$?; return 0; }

setup() {
  ROOT=$(mktemp -d /tmp/cca-test.XXXXXX)
  export CCA_CONFIG_DIR="$ROOT/.claude"
  export CCA_IDENTITY_FILE="$ROOT/.claude.json"
  mkdir -p "$CCA_CONFIG_DIR"
  login_as work
}

teardown() { [ -n "$ROOT" ] && rm -rf "$ROOT"; }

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
  "projects": { "/some/path": { "history": ["keep me"] } },
  "mcpServers": { "demo": { "command": "demo" } }
}
EOF
  printf '{"claudeAiOauth":{"accessToken":"at-%s-%s","refreshToken":"rt-%s-%s"}}\n' \
    "$who" "$nonce" "$who" "$nonce" > "$CCA_CONFIG_DIR/.credentials.json"
  chmod 600 "$CCA_CONFIG_DIR/.credentials.json"
}

sum()   { sha256sum "$1" | cut -d' ' -f1; }
perms() { stat -c '%a' "$1"; }
active(){ jq -r '.oauthAccount.accountUuid' "$CCA_IDENTITY_FILE"; }

# ------------------------------------------------------------------ tests ----

[ -x "$SCRIPT" ] || { echo "FATAL: $SCRIPT missing or not executable"; exit 1; }

echo "save"
setup
run save work
check "exits 0"                     "$RC" 0
check "credentials snapshotted"     "$(sum "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json")" "$(sum "$CCA_CONFIG_DIR/.credentials.json")"
check "identity captured"           "$(jq -r '.oauthAccount.accountUuid' "$CCA_CONFIG_DIR/auth-profiles/work/identity.json")" "uuid-work"
check "userID captured"             "$(jq -r '.userID' "$CCA_CONFIG_DIR/auth-profiles/work/identity.json")" "uid-work"
check "store dir is 700"            "$(perms "$CCA_CONFIG_DIR/auth-profiles")" "700"
check "credentials copy is 600"     "$(perms "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json")" "600"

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
run use work                         # no --force-running, real CLI sessions live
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

echo
echo "use: the actual switch"
login_as personal 2                  # token rotated since `save personal`
rotated=$(sum "$CCA_CONFIG_DIR/.credentials.json")
run use work --force-running
check "switch exits 0"              "$RC" 0
check "now active: work"            "$(active)" "uuid-work"
check "userID swapped too"          "$(jq -r '.userID' "$CCA_IDENTITY_FILE")" "uid-work"
check "credentials restored"        "$(sum "$CCA_CONFIG_DIR/.credentials.json")" "$(sum "$CCA_CONFIG_DIR/auth-profiles/work/credentials.json")"
check "restored creds are 600"      "$(perms "$CCA_CONFIG_DIR/.credentials.json")" "600"
check "outgoing auto-snapshotted"   "$(sum "$CCA_CONFIG_DIR/auth-profiles/personal/credentials.json")" "$rotated"
check "other keys preserved"        "$(jq -r '.projects."/some/path".history[0]' "$CCA_IDENTITY_FILE")" "keep me"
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

teardown

echo
echo "read-only against the real config"
unset CCA_CONFIG_DIR CCA_IDENTITY_FILE
real_before=$(sum "$HOME/.claude.json")
run current
check "real current exits 0"        "$RC" 0
contains "real current shows email" "$OUT" "@"
run list
check "real list exits 0"           "$RC" 0
check "real config unmodified"      "$(sum "$HOME/.claude.json")" "$real_before"

echo
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
