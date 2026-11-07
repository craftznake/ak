#!/usr/bin/env sh
# Hermetic self-test for bin/ak. No real terminal tool is touched: a fake `hc`
# is first on PATH and every test asserts that the fake is what ran.
#
# Covers: durable send + monotonic ids, ack (the handled/ move), verify-before-
# push refusing a non-agent target (the nvim incident regression), undelivered
# marking, delivered vs unconfirmed, `ak done` pushing to the bound primary,
# `ak ls` flags, and the spawn handshake.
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
label) exit 0 ;;
esac
exit 0
STUB
chmod +x "$tmp/bin/hc"
PATH="$tmp/bin:$PATH"
export PATH

is "the fake terminal tool is what runs" "$(command -v hc)" "$tmp/bin/hc"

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
AK_SPAWN_SECS=1 run_ak spawn deadmate "$tmp/brief.md" >"$tmp/out" 2>"$tmp/err" || rc=$?
if [ "$rc" -ne 0 ]; then ok "spawn fails when the agent never becomes live"; else bad "spawn fails when the agent never becomes live"; fi
like "the error says the brief was not delivered" "$(cat "$tmp/err")" "NOT delivered"
is "the crew is marked spawn-failed" \
    "$(awk -F= '$1=="state" { print $2 }' "$tmp/repo/.ak/crew/deadmate/meta")" "spawn-failed"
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
AK_SPAWN_SECS=2 run_ak spawn livemate "$tmp/brief.md" >"$tmp/out" 2>"$tmp/err" || rc=$?
rc_is "spawn succeeds when the brief is delivered" "$rc" 0
is "the crew is running" \
    "$(awk -F= '$1=="state" { print $2 }' "$tmp/repo/.ak/crew/livemate/meta")" "running"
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

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
