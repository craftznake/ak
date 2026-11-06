#!/usr/bin/env sh
# Worker done/reply stdin preserves shell metacharacters and durable artifacts.
set -eu

AK=$(cd "$(dirname "$0")/.." && pwd)/bin/ak
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ak-worker-stdin.XXXXXX")
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT HUP INT TERM

git init -q "$tmp"
git -C "$tmp" config user.email worker-stdin@example.invalid
git -C "$tmp" config user.name "ak worker stdin test"
git -C "$tmp" commit -q --allow-empty -m init

slug=stdin-fixture
worker="$tmp/worker"
mkdir -p "$worker/.agent-kit" "$tmp/.agent-kit/crew/$slug"
cat >"$tmp/.agent-kit/role" <<EOF
role=worker
slug=$slug
primary_repo=$tmp
primary_session=test
primary_target=wake-time-target
EOF
cat >"$tmp/.agent-kit/crew/$slug/meta" <<EOF
slug=$slug
repo=$tmp
worktree=$worker
branch=ak/$slug
vcs=git
brief=$tmp/.agent-kit/crew/$slug/brief.md
EOF
printf 'schema=ak-crew-state.v1\nstate=running\n' >"$tmp/.agent-kit/crew/$slug/state"
mkdir -p "$tmp/.agent-kit"
printf 'session=test\ntarget=\ninject=1\n' >"$tmp/.agent-kit/primary"
export AK_NO_NOTIFY=1 AK_DEBUG_WAKE="$tmp/wake.log"

BODY=$(printf 'Report with `find`, $HOME, $(literal-substitution), and\nsecond line with `cargo build`.')
# A legacy inline argument is expanded by the invoking shell before ak starts.
legacy=$(sh -c 'printf "%s" "legacy `printf command-substitution` $HOME"')
[ "$legacy" = "legacy command-substitution $HOME" ] || { echo "FAIL: legacy-shell repro unexpected: [$legacy]" >&2; exit 1; }
echo "legacy inline shell expansion reproduced (backticks executed before ak)"

# The fixture worktree is a real repository so ak's repo-root role lookup works.
git init -q "$worker"
git -C "$worker" config user.email worker@example.invalid
git -C "$worker" config user.name worker
git -C "$worker" commit -q --allow-empty -m init
mkdir -p "$worker/.agent-kit"
cp "$tmp/.agent-kit/role" "$worker/.agent-kit/role"
(cd "$worker" && printf '%s\n' "$BODY" | "$AK" done >"$tmp/done.out" 2>&1) && done_rc=0 || done_rc=$?
# A registration file with no target is a broken wake path, not an absent
# registration: the report is written, the wake is recorded undelivered, and
# the command exits non-zero instead of reporting a delivered handback.
[ "$done_rc" -ne 0 ] || { echo "FAIL: empty registration target exited 0" >&2; exit 1; }
grep -q '^crew reported: stdin-fixture$' "$tmp/done.out" || { echo "FAIL: report was not written for an empty registration target" >&2; exit 1; }
grep -q 'has no target' "$tmp/done.out" || { echo "FAIL: missing empty-target warning" >&2; exit 1; }
grep -q '^undelivered_at=' "$tmp/.agent-kit/crew/$slug/state" || { echo "FAIL: undelivered_at not recorded for an empty target" >&2; exit 1; }
if grep -q 'wake-time-target' "$tmp/done.out" 2>/dev/null; then echo "FAIL: done woke the stale marker target" >&2; exit 1; fi
if grep -q 'wake-time-target' "$tmp/wake.log" 2>/dev/null; then echo "FAIL: stale marker target was woken" >&2; exit 1; fi
report="$tmp/.agent-kit/crew/$slug/report.md"
chat="$tmp/.agent-kit/crew/$slug/chat.log"
inbox="$tmp/.agent-kit/inbox"
for file in "$report" "$chat" "$inbox"/*.md; do
    [ -f "$file" ] || { echo "FAIL: missing durable output: $file" >&2; exit 1; }
    grep -Fq '`find`' "$file" || { echo "FAIL: backticks missing from $file" >&2; exit 1; }
    grep -Fq '$HOME' "$file" || { echo "FAIL: dollar sign missing from $file" >&2; exit 1; }
    grep -Fq '$(literal-substitution)' "$file" || { echo "FAIL: literal command substitution missing from $file" >&2; exit 1; }
    grep -Fq 'second line with `cargo build`.' "$file" || { echo "FAIL: multiline content missing from $file" >&2; exit 1; }
done
[ "$(grep -c '^worker[[:space:]]' "$chat")" -eq 1 ] || { echo "FAIL: chat entry missing or duplicated" >&2; exit 1; }
# The debug hook records the framed wake text; the stale marker target is never
# typed at, so nothing but the framed line may appear.
grep -q '^\[crew stdin-fixture\]' "$tmp/wake.log" || { echo "FAIL: framed wake content missing" >&2; exit 1; }
[ "$(grep -c '^\[crew stdin-fixture\]' "$tmp/wake.log")" -eq 1 ] || { echo "FAIL: framed wake content duplicated" >&2; exit 1; }
# A stale marker target cannot override an empty live registration.
grep -Fq 'state=reported' "$tmp/.agent-kit/crew/$slug/state" || { echo "FAIL: crew state not reported" >&2; exit 1; }
echo "stdin done content round-trips to report.md, chat.log, inbox; PASS"

# Verify reply uses the live registration (empty here) rather than the stale marker.
(cd "$worker" && printf 'reply `literal` $HOME\n' | "$AK" reply - >"$tmp/reply.out" 2>&1) && reply_rc=0 || reply_rc=$?
[ "$reply_rc" -ne 0 ] || { echo "FAIL: reply with an empty registration target exited 0" >&2; exit 1; }
grep -q 'has no target' "$tmp/reply.out" || { echo "FAIL: missing empty-target warning on reply" >&2; exit 1; }
grep -Fq 'reply `literal` $HOME' "$chat" || { echo "FAIL: reply stdin did not reach chat.log" >&2; exit 1; }
echo "stdin reply content round-trips to chat.log; PASS"

# A current registration wins over the stale target captured at spawn.
printf 'session=test\ntarget=live-target\ninject=0\n' >"$tmp/.agent-kit/primary"
(cd "$worker" && printf 'reply uses live registration\n' | "$AK" reply >"$tmp/reply-live.out" 2>&1)
grep -q 'primary wake disabled in registration' "$tmp/reply-live.out" || { echo "FAIL: reply ignored current inject setting" >&2; exit 1; }
grep -q 'reply uses live registration' "$chat" || { echo "FAIL: live-registration reply missing from chat" >&2; exit 1; }
echo "worker reply uses current primary registration; PASS"
