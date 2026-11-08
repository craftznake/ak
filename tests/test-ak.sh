#!/usr/bin/env sh
# Hermetic self-test for bin/ak. No real terminal tool is touched: fake `hc`
# and `rex` are first on PATH and every test asserts that a fake is what ran.
#
# Covers: durable send + monotonic ids, ack (the handled/ move), verify-before-
# push refusing a non-agent target (the nvim incident regression), undelivered
# marking, delivered vs unconfirmed, `ak done` pushing to the bound primary,
# `ak ls` flags, the proven primary bind, `ak ls --probe`'s stale flag, the
# spawn handshake, and `ak prune` with its three gates.
set -eu

AK=$(cd "$(dirname "$0")/.." && pwd)/bin/ak
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ak-test.XXXXXX")
export STUB_DIR="$tmp/stub"
export STUB_LOG="$tmp/stub/calls.log"
export AK_CONFIRM_SECS=1
export AK_ACK_GRACE_SECS=600

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok %d - %s\n' "$pass" "$1"; }
bad() { fail=$((fail + 1)); printf 'not ok - %s\n' "$1"; }
is() {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want [$3], got [$2])"; fi
}
like() {
    case $2 in *"$3"*) ok "$1" ;; *) bad "$1 (want [$3] in [$2])" ;; esac
}
unlike() {
    case $2 in *"$3"*) bad "$1 (unexpected [$3] in [$2])" ;; *) ok "$1" ;; esac
}
rc_is() {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want rc $3, got $2)"; fi
}

cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT HUP INT TERM

# --- fixtures ---------------------------------------------------------------

git init -q "$tmp/repo" 2>/dev/null || {
    mkdir -p "$tmp/repo"
    git -C "$tmp/repo" init -q
}
git -C "$tmp/repo" config user.email ak@example.invalid
git -C "$tmp/repo" config user.name "ak test"
: >"$tmp/repo/README"
git -C "$tmp/repo" add README
git -C "$tmp/repo" commit -q -m init

mkdir -p "$STUB_DIR" "$tmp/bin"
: >"$STUB_LOG"

# A fake `hc` that answers from fixtures and records every invocation.
cat >"$tmp/bin/hc" <<'STUB'
#!/usr/bin/env sh
printf '%s\n' "$*" >>"$STUB_LOG"
case $1 in
get)
    if [ -f "$STUB_DIR/get-$2.json" ]; then
        cat "$STUB_DIR/get-$2.json"
        exit 0
    fi
    printf 'not_found: %s\n' "$2" >&2
    exit 3
    ;;
send)
    printf '%s\n' "$2" >"$STUB_DIR/last-send-target"
    printf '%s\n' "$3" >"$STUB_DIR/last-send-text"
    if [ -f "$STUB_DIR/send-fail" ]; then
        exit 1
    fi
    if [ -f "$STUB_DIR/after-$2.json" ]; then
        cp "$STUB_DIR/after-$2.json" "$STUB_DIR/get-$2.json"
    fi
    exit 0
    ;;
run)
    printf '{"address":"t9"}\n'
    exit 0
    ;;
kill)
    # A pane that was never live has nothing to close: the same not_found shape
    # `hc get` gives for a dead terminal.
    if [ -f "$STUB_DIR/get-$2.json" ]; then
        exit 0
    fi
    printf 'not_found: %s\n' "$2" >&2
    exit 3
    ;;
rm) exit 0 ;;
label) exit 0 ;;
esac
exit 0
STUB
chmod +x "$tmp/bin/hc"
PATH="$tmp/bin:$PATH"
export PATH

is "the fake terminal tool is what runs" "$(command -v hc)" "$tmp/bin/hc"

# A fake `rex` that mimics the real block selector: -b takes a bare block, -s
# scopes it to a session, and a composite session@block in -b is rejected the
# way the real CLI rejects it. Only the session@block in $STUB_DIR/rex-live is
# live; everything else is a dead block.
cat >"$tmp/bin/rex" <<'STUB'
#!/usr/bin/env sh
printf '%s\n' "$*" >>"$REX_LOG"
[ "$1" = block ] && [ "$2" = call ] || { printf 'fake rex: unsupported: %s\n' "$*" >&2; exit 2; }
shift 2
blk= sess= method=
while [ $# -gt 0 ]; do
    case $1 in
    -b) blk=$2; shift 2 ;;
    -s) sess=$2; shift 2 ;;
    -*) shift ;;
    *) method=$1; shift ;;
    esac
done
case $blk in
*@*)
    printf 'Error: block target "%s" not found: "%s" is a session ID, not a block\n' "$blk" "$blk" >&2
    exit 3
    ;;
esac
[ -n "$sess" ] || { printf 'Error: block target "%s" not found\n' "$blk" >&2; exit 3; }
[ "$method" = program_status ] || { printf 'fake rex: unsupported method: %s\n' "$method" >&2; exit 2; }
want=$(cat "$STUB_DIR/rex-live" 2>/dev/null || true)
if [ -n "$want" ] && [ "$sess@$blk" = "$want" ]; then
    printf '{"records":[{"state":"done","app":"pi"}]}\n'
    exit 0
fi
printf 'Error: block target "%s" not found: session scope: session "%s" not found\n' "$blk" "$sess" >&2
exit 3
STUB
chmod +x "$tmp/bin/rex"
export REX_LOG="$tmp/rex.log"
: >"$REX_LOG"

# t5: a live agent that starts working when it is sent something.
cat >"$STUB_DIR/get-t5.json" <<'JSON'
{"address":"t5","state":"live","status":{"app":"pi","state":"idle"},"turn":1}
JSON
cat >"$STUB_DIR/after-t5.json" <<'JSON'
{"address":"t5","state":"live","status":{"app":"pi","state":"working"},"turn":2}
JSON
# t1: a live terminal with no agent behind it - the nvim-in-a-checkout case.
cat >"$STUB_DIR/get-t1.json" <<'JSON'
{"address":"t1","state":"live","status":null,"turn":0}
JSON
# t6: a live agent that never acknowledges the push.
cat >"$STUB_DIR/get-t6.json" <<'JSON'
{"address":"t6","state":"live","status":{"app":"pi","state":"idle"},"turn":1}
JSON

make_crew() {
    d="$tmp/repo/.ak/crew/$1"
    mkdir -p "$d/inbox/handled"
    cat >"$d/meta" <<EOF
name=$1
worktree=$tmp/repo
target=$2
state=running
started_at=2024-01-01T00:00:00Z
agent=pi
EOF
    : >"$d/log"
}

run_ak() { (cd "$tmp/repo" && "$AK" "$@"); }
# run_ak with PI_SESSION_ID removed, to prove parent= is left empty rather than
# invented when a human runs ak spawn from a plain shell.
run_ak_nosession() { (cd "$tmp/repo" && env -u PI_SESSION_ID "$AK" "$@"); }

# --- 1. durable send, monotonic ids, ack -----------------------------------
echo "== send is durable and ids are monotonic =="
run_ak primary t5 >/dev/null
make_crew crewA t5

body='first line
-- a dashes line
backticks `date` and $(rm -rf /) stay literal
	tab, "quotes" and no trailing blank line'
rc=0
run_ak send crewA "$body" >"$tmp/out" 2>&1 || rc=$?
rc_is "send to a live agent succeeds" "$rc" 0
inbox="$tmp/repo/.ak/crew/crewA/inbox"
[ -f "$inbox/001.md" ] && ok "first message is 001.md" || bad "first message is 001.md"
like "message header records the delivery" "$(cat "$inbox/001.md")" "state=delivered"
is "message body survives verbatim" \
    "$(awk 'f { print } /^---$/ { f = 1 }' "$inbox/001.md")" "$body"
like "the push used the crew target" "$(cat "$STUB_DIR/last-send-target")" "t5"
is "the push payload is one line" \
    "$(wc -l <"$STUB_DIR/last-send-text" | tr -d ' ')" "1"
like "the push payload points at the message file" \
    "$(cat "$STUB_DIR/last-send-text")" "$inbox/001.md"

run_ak send crewA "second message" >/dev/null
[ -f "$inbox/002.md" ] && ok "second message is 002.md" || bad "second message is 002.md"

mv "$inbox/001.md" "$inbox/handled/001.md"
is "ack by moving to handled/ leaves one unread" \
    "$(ls "$inbox"/*.md 2>/dev/null | wc -l | tr -d ' ')" "1"

run_ak send crewA "third message" >/dev/null
[ -f "$inbox/003.md" ] && ok "ids are never reused after an ack" || bad "ids are never reused after an ack"

# --- 2. verify before push: the nvim incident ------------------------------
echo "== verify before push refuses a non-agent target =="
make_crew crewNvim t1
: >"$STUB_LOG"
rc=0
run_ak send crewNvim "a crew report" >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "send refuses a non-agent target"; else bad "send refuses a non-agent target"; fi
if grep -q '^send ' "$STUB_LOG"; then
    bad "nothing was typed into the target"
else
    ok "nothing was typed into the target"
fi
like "the refusal names the target" "$(cat "$tmp/err")" "t1"
like "the refusal says why" "$(cat "$tmp/err")" "not a proven live agent"
like "the message is kept undelivered" \
    "$(cat "$tmp/repo/.ak/crew/crewNvim/inbox/001.md")" "state=undelivered"
like "the undelivered event is logged" \
    "$(cat "$tmp/repo/.ak/crew/crewNvim/log")" "undelivered"

# --- 3. ak ls flags --------------------------------------------------------
echo "== ak ls flags =="
: >"$STUB_LOG"
run_ak ls >"$tmp/ls"
like "ls has a header" "$(cat "$tmp/ls")" "CREW"
row=$(grep '^crewNvim' "$tmp/ls")
is "ls counts the undelivered message" "$(printf '%s\n' "$row" | awk '{ print $4 }')" "1"
like "ls flags the undelivered message" "$row" "undelivered"
is "ls does not need the transport" "$(wc -l <"$STUB_LOG" | tr -d ' ')" "0"
row=$(AK_ACK_GRACE_SECS=0 run_ak ls | grep '^crewNvim')
like "ls flags an unacked inbox past the grace window" "$row" "unacked"

# --- 4. delivered vs unconfirmed ------------------------------------------
echo "== delivered vs unconfirmed =="
make_crew crewMute t6
rc=0
run_ak send crewMute "are you there" >"$tmp/out" 2>&1 || rc=$?
rc_is "an unconfirmed wake is not a hard failure" "$rc" 0
like "the message says the wake was not confirmed" "$(cat "$tmp/out")" "NOT confirmed"
like "the message records unconfirmed" \
    "$(cat "$tmp/repo/.ak/crew/crewMute/inbox/001.md")" "state=unconfirmed"
row=$(run_ak ls | grep '^crewMute')
is "ls counts unconfirmed wakes" "$(printf '%s\n' "$row" | awk '{ print $5 }')" "1"
like "ls flags the unconfirmed wake" "$row" "unconfirmed"

# --- 5. ak done pushes to the bound primary -------------------------------
echo "== ak done pushes to the bound primary =="
mkdir -p "$tmp/repo/work/crewA"
printf 'crewA\n' >"$tmp/repo/work/crewA/.ak-crew"
# The primary idles between turns; put the fixture back to that state.
cat >"$STUB_DIR/get-t5.json" <<'JSON'
{"address":"t5","state":"live","status":{"app":"pi","state":"idle"},"turn":1}
JSON
: >"$STUB_LOG"
rc=0
(
    cd "$tmp/repo/work/crewA" && "$AK" done <<'AK_MESSAGE'
fixed the flaky wait, suite green
files: tests/x.sh
AK_MESSAGE
) >"$tmp/out" 2>&1 || rc=$?
rc_is "done succeeds when the report is delivered" "$rc" 0
report="$tmp/repo/.ak/crew/crewA/report.md"
[ -f "$report" ] && ok "the report is written" || bad "the report is written"
like "the report keeps the whole body" "$(cat "$report")" "files: tests/x.sh"
is "the crew is marked done" \
    "$(awk -F= '$1=="state" { print $2 }' "$tmp/repo/.ak/crew/crewA/meta")" "done"
is "the report went to the bound primary" "$(cat "$STUB_DIR/last-send-target")" "t5"
like "the primary gets a pointer, not a wall of text" \
    "$(cat "$STUB_DIR/last-send-text")" "report.md"
like "the wake is logged as delivered" \
    "$(tail -n 1 "$tmp/repo/.ak/crew/crewA/log")" "delivered"

rm -f "$tmp/repo/.ak/primary"
rc=0
(cd "$tmp/repo/work/crewA" && AK_PRIMARY= "$AK" done "no primary here") >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "done fails loudly with no primary bound"; else bad "done fails loudly with no primary bound"; fi
like "the report is still kept" "$(cat "$report")" "no primary here"
like "the error points at the report" "$(cat "$tmp/err")" "report kept at"

rc=0
run_ak primary t5 >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "a crew target cannot be bound as the primary"; else bad "a crew target cannot be bound as the primary"; fi
printf 't9\n' >"$tmp/repo/.ak/primary"

# --- 6. spawn: validation and the failed handshake ------------------------
echo "== spawn =="
printf '# Task\nDo the thing.\n' >"$tmp/brief-nocriteria.md"
rc=0
run_ak spawn nospec "$tmp/brief-nocriteria.md" >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "spawn rejects a brief without acceptance criteria"; else bad "spawn rejects a brief without acceptance criteria"; fi
if [ -e "$tmp/repo/.ak/crew/nospec" ]; then bad "a rejected brief creates no crew"; else ok "a rejected brief creates no crew"; fi

cat >"$tmp/brief.md" <<'BRIEF'
# Task
Try to wake a mate that never becomes an agent.

## Acceptance criteria
The crew is marked spawn-failed and ak exits non-zero.
BRIEF

# t9 (what the fake `run` returns) is a live terminal with no agent behind it.
cat >"$STUB_DIR/get-t9.json" <<'JSON'
{"address":"t9","state":"live","status":null,"turn":0}
JSON
: >"$STUB_LOG"
rc=0
AK_SPAWN_SECS=1 run_ak_nosession spawn deadmate "$tmp/brief.md" >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "spawn fails when the agent never becomes live"; else bad "spawn fails when the agent never becomes live"; fi
like "the error says the brief was not delivered" "$(cat "$tmp/err")" "NOT delivered"
is "the crew is marked spawn-failed" \
    "$(awk -F= '$1=="state" { print $2 }' "$tmp/repo/.ak/crew/deadmate/meta")" "spawn-failed"
is "meta records an empty parent without a session id" \
    "$(awk -F= '$1=="parent" { print $2 }' "$tmp/repo/.ak/crew/deadmate/meta")" ""
like "the recorded brief carries the working contract" \
    "$(cat "$tmp/repo/.ak/crew/deadmate/brief.md")" "Working contract"
like "the recorded brief carries the never-poll rule" \
    "$(cat "$tmp/repo/.ak/crew/deadmate/brief.md")" "Do not poll"
[ -f "$tmp/repo/.ak/worktrees/deadmate/.ak-crew" ] &&
    ok "the worktree exists with its crew marker" ||
    bad "the worktree exists with its crew marker"
if grep -q '^send t9' "$STUB_LOG"; then
    bad "the brief was not typed into a non-agent"
else
    ok "the brief was not typed into a non-agent"
fi
like "ls flags the failed spawn" "$(run_ak ls | grep '^deadmate')" "spawn-failed"

# Now the same handshake with an agent that answers.
cat >"$STUB_DIR/get-t9.json" <<'JSON'
{"address":"t9","state":"live","status":{"app":"pi","state":"idle"},"turn":1}
JSON
cat >"$STUB_DIR/after-t9.json" <<'JSON'
{"address":"t9","state":"live","status":{"app":"pi","state":"working"},"turn":2}
JSON
: >"$STUB_LOG"
rc=0
AK_SPAWN_SECS=2 PI_SESSION_ID=abc run_ak spawn livemate "$tmp/brief.md" >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "spawn succeeds when the brief is delivered" "$rc" 0
is "the crew is running" \
    "$(awk -F= '$1=="state" { print $2 }' "$tmp/repo/.ak/crew/livemate/meta")" "running"
is "meta records the spawning session as parent" \
    "$(awk -F= '$1=="parent" { print $2 }' "$tmp/repo/.ak/crew/livemate/meta")" "abc"
like "the brief pointer is pushed to the new agent" \
    "$(cat "$STUB_DIR/last-send-text")" "brief.md"
like "the brief pointer tells the mate to stop after its turn" \
    "$(cat "$STUB_DIR/last-send-text")" "the next push wakes you"

# --- 7. ak read ------------------------------------------------------------
echo "== ak read =="
run_ak read crewMute >"$tmp/out"
like "read shows the unread inbox" "$(cat "$tmp/out")" "are you there"
like "read shows a live status line" "$(cat "$tmp/out")" "pi idle"
run_ak read crewA >"$tmp/out"
like "read shows the report" "$(cat "$tmp/out")" "== report =="
like "read shows the report body" "$(cat "$tmp/out")" "no primary here"

# --- 8. an unconfirmed brief fails the spawn -------------------------------
echo "== an unconfirmed brief is not a delivered brief =="
cat >"$tmp/brief-mute.md" <<'BRIEF'
# Task
Hand a brief to a live agent that never reacts to it.

## Acceptance criteria
The crew is marked spawn-failed and ak exits non-zero.
BRIEF

# t9 is a live agent, and nothing changes after the push: typed, never confirmed.
cat >"$STUB_DIR/get-t9.json" <<'JSON'
{"address":"t9","state":"live","status":{"app":"pi","state":"idle"},"turn":1}
JSON
rm -f "$STUB_DIR/after-t9.json"
: >"$STUB_LOG"
rc=0
AK_SPAWN_SECS=2 run_ak spawn mutemate "$tmp/brief-mute.md" >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "spawn fails when the brief is typed but never confirmed"; else bad "spawn fails when the brief is typed but never confirmed"; fi
like "the unconfirmed spawn error says the brief was NOT delivered" "$(cat "$tmp/err")" "NOT delivered"
is "an unconfirmed brief marks the crew spawn-failed" \
    "$(awk -F= '$1=="state" { print $2 }' "$tmp/repo/.ak/crew/mutemate/meta")" "spawn-failed"
if grep -q '^send t9' "$STUB_LOG"; then
    ok "the unconfirmed brief was typed, not refused"
else
    bad "the unconfirmed brief was typed, not refused"
fi
like "the log records the unconfirmed rc" \
    "$(tail -n 1 "$tmp/repo/.ak/crew/mutemate/log")" "rc=12"
# --- 9. the primary bind is proven before it is recorded -------------------
echo "== the primary bind is proven, and a stale bind is visible =="
is "the fake rex is what runs" "$(command -v rex)" "$tmp/bin/rex"
live='session:01a1c0de-0000-7a6f-bc40-752105cdb5d4@block:01a1c0de-1111-7c87-beb6-7b41c9a0c1d1'
dead='session:01a1dead-0000-7a6f-bc40-752105cdb5d4@block:01a1dead-1111-7c87-beb6-7b41c9a0c1d1'
printf '%s\n' "$live" >"$STUB_DIR/rex-live"
printf 't5\n' >"$tmp/repo/.ak/primary"

# The rex target is ak's own composite; rex itself takes -b <block> -s <session>.
: >"$REX_LOG"
rc=0
AK_TRANSPORT=rex run_ak primary "$dead" >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "ak primary refuses an unprovable target" "$rc" 1
like "the refusal names the target" "$(cat "$tmp/err")" "block:01a1dead-1111"
like "the refusal says why" "$(cat "$tmp/err")" "not a proven live agent"
like "the refusal points at the record" "$(cat "$tmp/err")" ".ak/primary unchanged"
is "an unprovable bind stores nothing" "$(cat "$tmp/repo/.ak/primary")" "t5"
is "an unprovable bind stores no transport" "$(cat "$tmp/repo/.ak/transport")" "hc"

rc=0
AK_TRANSPORT=rex run_ak primary "$live" >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "ak primary proves and stores a live target" "$rc" 0
is "the proven target is stored" "$(cat "$tmp/repo/.ak/primary")" "$live"
is "the transport is stored with it" "$(cat "$tmp/repo/.ak/transport")" "rex"
like "the probe split session@block into -s and -b" "$(cat "$REX_LOG")" \
    "block call -b block:01a1c0de-1111-7c87-beb6-7b41c9a0c1d1 -s session:01a1c0de-0000-7a6f-bc40-752105cdb5d4 program_status"

# Reading the binding back says whether it still holds; it never writes.
rc=0
AK_TRANSPORT=rex run_ak primary >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "ak primary read succeeds on a live bind" "$rc" 0
is "the read still prints the target first" "$(sed -n 1p "$tmp/out")" "$live"
like "the read states it is proven live" "$(cat "$tmp/out")" "proven live:"

# Plain `ak ls` stays file-only; --probe is the opt-in transport call.
: >"$REX_LOG"
run_ak ls >"$tmp/ls"
unlike "plain ls never flags the primary" "$(cat "$tmp/ls")" "primary-stale"
is "plain ls makes no transport call" "$(wc -l <"$REX_LOG" | tr -d ' ')" "0"

: >"$REX_LOG"
run_ak ls --probe >"$tmp/ls"
unlike "ls --probe does not flag a provable primary" "$(cat "$tmp/ls")" "primary-stale"
is "ls --probe makes exactly one probe" "$(wc -l <"$REX_LOG" | tr -d ' ')" "1"

: >"$STUB_DIR/rex-live" # the bound block is gone: reload, kill, or a stale pair
run_ak ls --probe >"$tmp/ls"
like "ls --probe flags a stale primary bind" "$(cat "$tmp/ls")" "primary-stale"
like "the stale flag names the target" "$(cat "$tmp/ls")" "$live"
like "the stale flag says why" "$(cat "$tmp/ls")" "cannot be proven live"

: >"$REX_LOG"
AK_PRIMARY="$dead" run_ak ls >"$tmp/ls"
unlike "plain ls stays silent about a stale bind" "$(cat "$tmp/ls")" "primary-stale"
is "plain ls stays file-only with a stale bind" "$(wc -l <"$REX_LOG" | tr -d ' ')" "0"

rc=0
AK_TRANSPORT=rex AK_PRIMARY="$dead" run_ak primary >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "ak primary read fails on a stale bind" "$rc" 1
is "the stale read still prints the target" "$(sed -n 1p "$tmp/out")" "$dead"
like "the stale read says why" "$(cat "$tmp/err")" "not a proven live agent"
is "the stale read leaves the record alone" "$(cat "$tmp/repo/.ak/primary")" "$live"
# --- 10. ak prune -----------------------------------------------------------
echo "== ak prune =="

# A crew with a real git worktree, so prune has something to delete and the
# workspace-forget path is the git one. Meta transport=hc keeps the fake first.
make_prunable() {
    d="$tmp/repo/.ak/crew/$1"
    wt="$tmp/repo/.ak/worktrees/$1"
    mkdir -p "$d/inbox/handled" "$tmp/repo/.ak/worktrees"
    git -C "$tmp/repo" worktree add -q --detach "$wt" >/dev/null 2>&1
    cat >"$d/meta" <<EOF
name=$1
worktree=$wt
target=$2
state=$3
started_at=2024-01-01T00:00:00Z
agent=pi
transport=hc
EOF
    : >"$d/log"
}
has_worktree() { git -C "$tmp/repo" worktree list | grep -q "$1"; }

# 8a. the happy path, asserted file by file.
make_prunable prunable t5 done
: >"$STUB_LOG"
rc=0
run_ak prune prunable >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "prune succeeds for a finished crew" "$rc" 0
is "prune reports every step that happened" "$(cat "$tmp/out")" \
    "pruned prunable: pane closed, workspace forgotten, worktree removed, record removed"
is "prune writes nothing to stderr on success" "$(cat "$tmp/err")" ""
[ -d "$tmp/repo/.ak/crew/prunable" ] && bad "the record is gone" || ok "the record is gone"
[ -e "$tmp/repo/.ak/worktrees/prunable" ] && bad "the worktree directory is gone" ||
    ok "the worktree directory is gone"
if has_worktree prunable; then bad "the workspace is forgotten"; else ok "the workspace is forgotten"; fi
like "the crew's pane was closed through the transport" "$(cat "$STUB_LOG")" "kill t5"

# 8b. a pane that is already dead, and a state=running crew whose target cannot
# be proven live: no gate, no false "pane closed", success.
make_prunable deadpane tdead running
: >"$STUB_LOG"
rc=0
run_ak prune deadpane >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "prune succeeds when the pane is already dead" "$rc" 0
is "a dead pane is not reported as closed" "$(cat "$tmp/out")" \
    "pruned deadpane: workspace forgotten, worktree removed, record removed"
[ -d "$tmp/repo/.ak/crew/deadpane" ] && bad "a dead-pane crew's record is gone" ||
    ok "a dead-pane crew's record is gone"
[ -e "$tmp/repo/.ak/worktrees/deadpane" ] && bad "a dead-pane crew's worktree is gone" ||
    ok "a dead-pane crew's worktree is gone"

# 8c. gate: uncommitted work in the worktree, then --force.
make_prunable dirty t5 done
printf 'unlanded work\n' >>"$tmp/repo/.ak/worktrees/dirty/README"
: >"$STUB_LOG"
rc=0
run_ak prune dirty >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "prune refuses a dirty worktree"; else bad "prune refuses a dirty worktree"; fi
like "the refusal names the crew" "$(cat "$tmp/err")" "refusing to prune dirty"
like "the refusal names the gate" "$(cat "$tmp/err")" "uncommitted changes"
like "the refusal says how to override it" "$(cat "$tmp/err")" "--force"
[ -d "$tmp/repo/.ak/crew/dirty" ] && ok "a refused prune keeps the record" ||
    bad "a refused prune keeps the record"
[ -d "$tmp/repo/.ak/worktrees/dirty" ] && ok "a refused prune keeps the worktree" ||
    bad "a refused prune keeps the worktree"
if grep -q '^kill ' "$STUB_LOG"; then bad "a refused prune closes no pane"; else
    ok "a refused prune closes no pane"
fi
rc=0
run_ak prune --force dirty >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "--force prunes past a dirty worktree" "$rc" 0
[ -d "$tmp/repo/.ak/crew/dirty" ] && bad "--force removes the dirty crew's record" ||
    ok "--force removes the dirty crew's record"
if has_worktree dirty; then bad "--force forgets the dirty crew's workspace"; else
    ok "--force forgets the dirty crew's workspace"
fi

# 8d. gate: state=running with a target that proves live, then --force.
make_prunable livecrew t5 running
: >"$STUB_LOG"
rc=0
run_ak prune livecrew >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "prune refuses a running crew whose target is live"; else
    bad "prune refuses a running crew whose target is live"
fi
like "the live gate names the target" "$(cat "$tmp/err")" "live agent"
[ -d "$tmp/repo/.ak/crew/livecrew" ] && ok "the live gate keeps the record" ||
    bad "the live gate keeps the record"
[ -d "$tmp/repo/.ak/worktrees/livecrew" ] && ok "the live gate keeps the worktree" ||
    bad "the live gate keeps the worktree"
rc=0
run_ak prune --force livecrew >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "--force prunes a running live crew" "$rc" 0
[ -d "$tmp/repo/.ak/crew/livecrew" ] && bad "--force removes the live crew's record" ||
    ok "--force removes the live crew's record"
like "--force still closes the live pane first" "$(cat "$STUB_LOG")" "kill t5"

# 8e. gate: unread mail in the inbox, then --force.
make_prunable unreadcrew t5 done
printf 'id=001\nsent_at=2024-01-01T00:00:00Z\nstate=delivered\n---\nread me\n' \
    >"$tmp/repo/.ak/crew/unreadcrew/inbox/001.md"
rc=0
run_ak prune unreadcrew >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "prune refuses an unread inbox"; else bad "prune refuses an unread inbox"; fi
like "the inbox gate counts the messages" "$(cat "$tmp/err")" "1 message(s)"
like "the inbox gate says what to do" "$(cat "$tmp/err")" "inbox/handled"
[ -f "$tmp/repo/.ak/crew/unreadcrew/inbox/001.md" ] &&
    ok "the inbox gate keeps the message" || bad "the inbox gate keeps the message"
rc=0
run_ak prune --force unreadcrew >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "--force prunes past an unread inbox" "$rc" 0
[ -d "$tmp/repo/.ak/crew/unreadcrew" ] && bad "--force removes the unread crew's record" ||
    ok "--force removes the unread crew's record"

# 8f. --dry-run changes nothing and exits 0, gated crew included.
make_prunable drycrew t5 done
: >"$STUB_LOG"
rc=0
run_ak prune --dry-run drycrew >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "--dry-run exits 0" "$rc" 0
like "--dry-run says what it would do" "$(cat "$tmp/out")" "would prune drycrew"
like "--dry-run names the pane it would close" "$(cat "$tmp/out")" "close pane t5"
[ -f "$tmp/repo/.ak/crew/drycrew/meta" ] && ok "--dry-run keeps the record" ||
    bad "--dry-run keeps the record"
[ -d "$tmp/repo/.ak/worktrees/drycrew" ] && ok "--dry-run keeps the worktree" ||
    bad "--dry-run keeps the worktree"
if has_worktree drycrew; then ok "--dry-run keeps the workspace"; else
    bad "--dry-run keeps the workspace"
fi
if grep -q '^kill ' "$STUB_LOG"; then bad "--dry-run closes no pane"; else
    ok "--dry-run closes no pane"
fi
make_prunable drydirty t5 done
printf 'unlanded work\n' >>"$tmp/repo/.ak/worktrees/drydirty/README"
rc=0
run_ak prune --dry-run drydirty >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "--dry-run on a gated crew still exits 0" "$rc" 0
like "--dry-run reports the gate it would hit" "$(cat "$tmp/out")" "would refuse drydirty"
[ -d "$tmp/repo/.ak/crew/drydirty" ] && ok "--dry-run leaves a gated crew alone" ||
    bad "--dry-run leaves a gated crew alone"

# 8g. unknown names, bad names and corrupt paths all change nothing.
make_prunable keeper t5 done
: >"$STUB_LOG"
rc=0
run_ak prune keeper nosuch >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "prune refuses an unknown crew"; else bad "prune refuses an unknown crew"; fi
like "the unknown crew error is explicit" "$(cat "$tmp/err")" "ak: error: no such crew: nosuch"
[ -d "$tmp/repo/.ak/crew/keeper" ] && ok "an unknown name spares the valid crew" ||
    bad "an unknown name spares the valid crew"
[ -d "$tmp/repo/.ak/worktrees/keeper" ] && ok "an unknown name spares the valid worktree" ||
    bad "an unknown name spares the valid worktree"
if grep -q '^kill ' "$STUB_LOG"; then bad "an unknown name closes no pane"; else
    ok "an unknown name closes no pane"
fi
rc=0
run_ak prune Bad_One >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "prune refuses an invalid slug"; else bad "prune refuses an invalid slug"; fi
like "the bad slug error says the rule" "$(cat "$tmp/err")" "bad crew name: Bad_One"
rc=0
run_ak prune >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "prune with no names is a usage error"; else
    bad "prune with no names is a usage error"
fi
make_prunable elsewhere t5 done
sed 's#^worktree=.*#worktree=/tmp/not-the-crew#' \
    "$tmp/repo/.ak/crew/elsewhere/meta" >"$tmp/meta.tmp"
mv "$tmp/meta.tmp" "$tmp/repo/.ak/crew/elsewhere/meta"
rc=0
run_ak prune --force elsewhere >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "--force still refuses a worktree outside .ak/worktrees"; else
    bad "--force still refuses a worktree outside .ak/worktrees"
fi
like "the path refusal names the recorded path" "$(cat "$tmp/err")" "recorded worktree is not"
[ -d "$tmp/repo/.ak/crew/elsewhere" ] && ok "the path refusal keeps the record" ||
    bad "the path refusal keeps the record"
[ -d "/tmp/not-the-crew" ] && bad "the path refusal leaves /tmp alone" ||
    ok "the path refusal leaves /tmp alone"

# 8h. several crews in one command, and --force leaving neighbours alone.
make_prunable multi1 t5 done
make_prunable multi2 t5 done
rc=0
run_ak prune multi1 multi2 >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "prune takes several names" "$rc" 0
is "one line per pruned crew" "$(wc -l <"$tmp/out" | tr -d ' ')" "2"
[ -d "$tmp/repo/.ak/crew/multi1" ] && bad "the first of two records is gone" ||
    ok "the first of two records is gone"
[ -d "$tmp/repo/.ak/crew/multi2" ] && bad "the second of two records is gone" ||
    ok "the second of two records is gone"
[ -d "$tmp/repo/.ak/crew/keeper" ] && ok "--force on other crews spares the neighbour" ||
    bad "--force on other crews spares the neighbour"
[ -f "$tmp/repo/README" ] && ok "prune leaves the repository itself alone" ||
    bad "prune leaves the repository itself alone"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
