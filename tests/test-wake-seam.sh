#!/usr/bin/env sh
# Wake-seam self-test: the primary wake contract across backends.
#
# Covers: backend_kind auto-detection, the raw-pane fallback refusal (the
# false-success regression that pasted a report into an nvim buffer), the
# undelivered_at record for a target that cannot be resolved, ak-primary.v1
# back-compat (a v1 file is a herdr primary), the Rex injector command shape,
# and the crew-spawn guard that refuses to spawn into a runtime the caller is
# not inside.
#
# Verified manually against the REAL Rex CLI (rex 0.0.1793645657-gd018d2, a
# throwaway session created and killed by this crew, never the user's blocks):
#   - `rex send -b <block>` accepts the payload on stdin (no positional text)
#     and pastes it WITHOUT submitting; `rex send-key -b <block> enter`
#     submits, and the command runs exactly once (no stray newline, no double
#     submit).
#   - `rex block inspect <block> --json` resolves a live block and exits 3 for
#     a missing one.
#   - `rex block call -b <block> program_status` returns
#     {"records":[{"state":"done","app":"pi",...}]} for a pi agent and
#     {"records":[]} for a plain shell - which is why an empty record counts as
#     "not an agent" in bin/ak.
# The automated suite below still uses stubs for Rex and Herdr so it needs no
# live server (the one live block is hc, isolated by HC_SESSION).
#
# Everything is stubbed except one live hc block, which uses its own
# HC_SESSION core (a separate server process) so it cannot touch the user's
# terminals, and removes every terminal it created.
set -eu

AK=$(cd "$(dirname "$0")/.." && pwd)/bin/ak
tmp=$(mktemp -d "${TMPDIR:-/tmp}/ak-wake-seam.XXXXXX")
stub="$tmp/stubs"
mkdir -p "$stub"

# The stubs record every invocation so the assertions can prove what did and
# did NOT get typed.
cat >"$stub/herdr" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$HERDR_STUB_LOG"
case "$*" in
"agent --help")
    printf 'Available commands:\n  prompt\n  send\n  wait\n'
    ;;
"agent get "*)
    printf '{"result":{"agent":{"agent_status":"%s"}}}\n' "${HERDR_STUB_STATUS:-idle}"
    ;;
"agent prompt "*|"agent send "*|"agent wait "*|"pane send-text "*|"pane send-keys "*) ;;
"pane get "*|"pane current "*)
    printf '{"result":{"pane":{"pane_id":"stub-pane","agent":"pi"}}}\n'
    ;;
"status "*)
    printf '{"server":{"running":true}}\n'
    ;;
*) ;;
esac
exit 0
STUB

cat >"$stub/rex" <<'STUB'
#!/bin/sh
# bin/ak passes "-S <endpoint> --autostart=false" ahead of the command; log the
# endpoint separately so the assertions can see both the selector and the call.
rex_ep=
if [ "$1" = "-S" ]; then
    rex_ep=$2
    shift 3
fi
printf '%s|%s\n' "$rex_ep" "$*" >>"$REX_STUB_LOG"
case "$*" in
"block inspect "*)
    [ "${REX_STUB_MISSING:-0}" = 1 ] && {
        printf 'Error: block target "x" not found\n' >&2
        exit 3
    }
    printf '{"block_id":"%s","cwd":"/tmp"}\n' "${REX_BLOCK:-block:stub}"
    ;;
"block call -b "*" program_status")
    case "${REX_STUB_STATE:-done}" in
    none) printf '{"records":[{"state":"none"}]}\n' ;;
    empty) printf '{"records":[]}\n' ;;
    *) printf '{"records":[{"state":"%s","app":"pi"}]}\n' "${REX_STUB_STATE:-done}" ;;
    esac
    ;;
"send -b "*)
    cat >"$REX_STUB_STDIN"
    ;;
*) ;;
esac
exit 0
STUB

chmod +x "$stub/herdr" "$stub/rex"

cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT HUP INT TERM

git init -q "$tmp"
git -C "$tmp" config user.email wake-seam@example.invalid
git -C "$tmp" config user.name "ak wake seam test"
git -C "$tmp" commit -q --allow-empty -m init

# Every section controls its own environment; nothing leaks in from the
# machine ak runs on. BASE_PATH is captured once so repeated clear_env calls
# cannot stack the stub directory onto PATH.
BASE_PATH=${BASE_PATH:-$PATH}
clear_env() {
    unset AK_BACKEND AK_WAKE_RAW_FALLBACK AK_NO_WAKE AK_HERDR_SESSION \
        HC_TERMINAL_ID HERDR_PANE_ID REX_BLOCK REX_SESSION REX_SERVER \
        HERDR_STUB_STATUS REX_STUB_STATE REX_STUB_MISSING REX_STUB_LOG \
        REX_STUB_STDIN REX_BIN_DIR HERDR_STUB_LOG 2>/dev/null || true
    PATH="$stub:$BASE_PATH"
    export PATH
    export AK_NO_NOTIFY=1 AK_WAKE_ACCEPT_TIMEOUT=500
}
run() { (cd "$tmp" && "$@"); }

# The suite must not depend on whether the machine has a real herdr/rex
# installed: the stub has to be what runs. Assert the tool the code will pick
# resolves inside $stub, and that the stub actually recorded a call.
assert_stub_tool() {
    tool=$1
    resolved=$(command -v "$tool" 2>/dev/null || true)
    case "$resolved" in
    "$stub"/*) : ;;
    *)
        echo "FAIL: test is not hermetic: $tool resolves to '${resolved:-nothing}', not the stub in $stub" >&2
        exit 1
        ;;
    esac
}
assert_stub_used() {
    log=$1
    what=$2
    [ -s "$log" ] || {
        echo "FAIL: test is not hermetic: a real $what was reachable (stub log $log is empty)" >&2
        exit 1
    }
}
# Mirror of bin/ak's rex_bin() resolution (REX_BIN_DIR first, then PATH), so
# the guard below checks exactly what the code under test will run.
rex_resolved() {
    if [ -n "${REX_BIN_DIR:-}" ] && [ -x "$REX_BIN_DIR/rex" ]; then
        printf '%s\n' "$REX_BIN_DIR/rex"
        return 0
    fi
    command -v rex 2>/dev/null
}
# bin/ak prefers $REX_BIN_DIR/rex over PATH, so the stub directory is exported
# there for every Rex section. Without this a host with a real rex installed
# would run the real CLI against the stub's fake block ids and the suite would
# fail (or, worse, pass for the wrong reason).
stub_rex() {
    export REX_BIN_DIR="$stub"
    export REX_STUB_LOG="$tmp/rex.log" REX_STUB_STDIN="$tmp/rex.stdin"
    [ "$(rex_resolved)" = "$stub/rex" ] || {
        echo "FAIL: test is not hermetic: a real rex was reachable ($(rex_resolved))" >&2
        exit 1
    }
    assert_stub_tool rex
}
stub_herdr() {
    export HERDR_STUB_LOG="$tmp/herdr.log"
    assert_stub_tool herdr
}

# A fixture crew with the given backend and terminal address, plus a primary
# registration.
mkcrew() {
    slug=$1
    backend=$2
    block=$3
    mkdir -p "$tmp/.agent-kit/crew/$slug"
    cat >"$tmp/.agent-kit/crew/$slug/meta" <<EOF
slug=$slug
repo=$tmp
worktree=$tmp
branch=ak/$slug
vcs=git
brief=$tmp/.agent-kit/crew/$slug/brief.md
backend=$backend
term_block=$block
EOF
    printf 'schema=ak-crew-state.v1\nstate=running\n' >"$tmp/.agent-kit/crew/$slug/state"
}

echo "== 1. backend_kind auto-detection =="
clear_env
[ "$(run env -u AK_BACKEND sh -c "\"$AK\" whoami" | awk -F': ' '$1=="backend"{print $2}')" = herdr ] || { echo "FAIL: bare environment should default to herdr" >&2; exit 1; }
[ "$(run env -u AK_BACKEND HERDR_PANE_ID=w0:p1 sh -c "\"$AK\" whoami" | awk -F': ' '$1=="backend"{print $2}')" = herdr ] || { echo "FAIL: HERDR_PANE_ID should select herdr" >&2; exit 1; }
[ "$(run env -u AK_BACKEND HC_TERMINAL_ID=t1 sh -c "\"$AK\" whoami" | awk -F': ' '$1=="backend"{print $2}')" = hc ] || { echo "FAIL: HC_TERMINAL_ID should select hc" >&2; exit 1; }
[ "$(run env AK_BACKEND=hc HC_TERMINAL_ID= HERDR_PANE_ID=w0:p1 sh -c "\"$AK\" whoami" | awk -F': ' '$1=="backend"{print $2}')" = hc ] || { echo "FAIL: explicit AK_BACKEND should win" >&2; exit 1; }
set +e
out=$(run env AK_BACKEND=rex sh -c "\"$AK\" crew-spawn x 'brief'" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: rex was accepted as a crew backend" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'unsupported AK_BACKEND' || { echo "FAIL: unknown backend did not fail loudly" >&2; exit 1; }
echo "backend-kind OK"

echo "== 2. raw pane fallback refused on an unverified Herdr target =="
clear_env
stub_herdr
export HERDR_STUB_STATUS=agent_not_found HERDR_STUB_LOG="$tmp/herdr-refuse.log"
mkcrew refuse herdr w31:p1
printf 'schema=ak-primary.v2\nbackend=herdr\nsession=default\ntarget=w31:p1\ninject=1\n' >"$tmp/.agent-kit/primary"
set +e
out=$(run "$AK" crew-report refuse "terraform report text" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: refusal exited 0 (false success)" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'not a live agent' || { echo "FAIL: no 'not a live agent' error" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'w31:p1' || { echo "FAIL: error did not name the target" >&2; exit 1; }
assert_stub_used "$HERDR_STUB_LOG" herdr
[ "$(grep -c 'pane send-text' "$HERDR_STUB_LOG" || true)" = 0 ] || { echo "FAIL: report text was typed into the pane" >&2; exit 1; }
[ "$(grep -c 'pane send-keys' "$HERDR_STUB_LOG" || true)" = 0 ] || { echo "FAIL: a keystroke reached the pane" >&2; exit 1; }
grep -q '^undelivered_at=' "$tmp/.agent-kit/crew/refuse/state" || { echo "FAIL: undelivered_at not recorded" >&2; exit 1; }
echo "raw-fallback-refusal OK"

echo "== 3. raw fallback still available with AK_WAKE_RAW_FALLBACK=1 =="
: >"$HERDR_STUB_LOG"
printf 'schema=ak-crew-state.v1\nstate=running\n' >"$tmp/.agent-kit/crew/refuse/state"
set +e
run env AK_WAKE_RAW_FALLBACK=1 "$AK" crew-report refuse "opt-in raw report" >"$tmp/optin.out" 2>&1
rc=$?
set -e
[ "$rc" = 0 ] || { echo "FAIL: opt-in raw fallback did not succeed" >&2; cat "$tmp/optin.out" >&2; exit 1; }
grep -q 'pane send-text w31:p1 \[crew refuse\] opt-in raw report' "$HERDR_STUB_LOG" || { echo "FAIL: opt-in send-text missing or unframed" >&2; exit 1; }
grep -q 'pane send-keys w31:p1 enter' "$HERDR_STUB_LOG" || { echo "FAIL: opt-in Enter missing" >&2; exit 1; }
grep -q 'explicitly enabled' "$tmp/optin.out" || { echo "FAIL: opt-in fallback did not warn" >&2; exit 1; }
echo "raw-fallback-opt-in OK"

echo "== 4. unresolvable target on the hc backend records undelivered_at =="
if ! command -v hc >/dev/null 2>&1; then
    echo "hc not installed; skipping the hc dead-target block"
else
clear_env
export AK_BACKEND=hc
mkcrew hcmiss hc t99
printf 'schema=ak-primary.v2\nbackend=hc\ntarget=t99\ninject=1\n' >"$tmp/.agent-kit/primary"
# hc derives its per-session socket from HC_SESSION, so keep the name short.
HC_SESSION="akws$$"
set +e
out=$(run env HC_SESSION="$HC_SESSION" "$AK" crew-report hcmiss "hc dead target" 2>&1)
rc=$?
set -e
if command -v hc >/dev/null 2>&1; then
    HC_SESSION="$HC_SESSION" hc server stop --json >/dev/null 2>&1 || true
    # hc keeps an (empty) per-session state directory after the server stops.
    rm -rf "$HOME/.local/state/herdr-core/$HC_SESSION"
fi
[ "$rc" -ne 0 ] || { echo "FAIL: missing hc target exited 0" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'not a live agent' || { echo "FAIL: no hc liveness error" >&2; exit 1; }
grep -q '^undelivered_at=' "$tmp/.agent-kit/crew/hcmiss/state" || { echo "FAIL: undelivered_at not recorded for hc" >&2; exit 1; }
echo "hc-dead-target OK"
fi

echo "== 5. ak-primary.v1 back-compat: a v1 file is a herdr primary =="
clear_env
stub_herdr
export HERDR_STUB_STATUS=idle HERDR_STUB_LOG="$tmp/herdr-v1.log"
mkcrew v1 herdr w0:p9
printf 'schema=ak-primary.v1\nsession=default\ntarget=w0:p9\nagent=pi\ninject=1\n' >"$tmp/.agent-kit/primary"
run "$AK" crew-report v1 "v1 registration probe" >"$tmp/v1.out" 2>&1 || { echo "FAIL: v1 registration wake failed" >&2; cat "$tmp/v1.out" >&2; exit 1; }
grep -q 'agent get w0:p9 --session default' "$HERDR_STUB_LOG" || { echo "FAIL: v1 target was not probed through herdr" >&2; exit 1; }
grep -q 'agent prompt w0:p9 \[\|agent send w0:p9 \[\|agent prompt w0:p9 \[crew v1\]' "$HERDR_STUB_LOG" || { echo "FAIL: v1 wake did not go through the herdr agent surface" >&2; cat "$HERDR_STUB_LOG" >&2; exit 1; }
[ -z "$(awk -F= '$1=="backend"{print $2}' "$tmp/.agent-kit/primary")" ] || { echo "FAIL: test fixture unexpectedly gained a backend field" >&2; exit 1; }
echo "v1-back-compat OK"

echo "== 6. Rex injector command shape =="
clear_env
stub_rex
export REX_BLOCK=block:abcdef REX_SESSION=session:1 REX_SERVER=unix:///tmp/rex-stub.sock
export REX_STUB_STATE=done
mkcrew rexcrew hc t1
run "$AK" primary-set >"$tmp/rex-set.out" 2>&1 || { echo "FAIL: primary-set from a Rex block failed" >&2; cat "$tmp/rex-set.out" >&2; exit 1; }
assert_stub_used "$REX_STUB_LOG" rex
pfile="$tmp/.agent-kit/primary"
grep -qx 'schema=ak-primary.v2' "$pfile" || { echo "FAIL: registration is not v2" >&2; exit 1; }
grep -qx 'backend=rex' "$pfile" || { echo "FAIL: registration backend is not rex" >&2; exit 1; }
grep -qx 'target=block:abcdef' "$pfile" || { echo "FAIL: registration target is not the Rex block" >&2; exit 1; }
grep -qx 'endpoint=unix:///tmp/rex-stub.sock' "$pfile" || { echo "FAIL: registration endpoint is not REX_SERVER" >&2; exit 1; }
: >"$REX_STUB_LOG"
run "$AK" crew-report rexcrew "rex injector probe" >"$tmp/rex.out" 2>&1 || { echo "FAIL: Rex wake failed" >&2; cat "$tmp/rex.out" >&2; exit 1; }
# The wake must be: resolve, probe status, send text on stdin, then Enter.
mapfile_calls() { sed 's/^[^|]*|//' "$REX_STUB_LOG"; }
[ "$(mapfile_calls | head -n 1)" = "block inspect block:abcdef --json" ] || { echo "FAIL: wake did not resolve the block first" >&2; cat "$REX_STUB_LOG" >&2; exit 1; }
[ "$(mapfile_calls | sed -n '2p')" = "block call -b block:abcdef program_status" ] || { echo "FAIL: wake did not probe program_status" >&2; exit 1; }
[ "$(mapfile_calls | sed -n '3p')" = "send -b block:abcdef" ] || { echo "FAIL: wake did not send text" >&2; exit 1; }
[ "$(mapfile_calls | sed -n '4p')" = "send-key -b block:abcdef enter" ] || { echo "FAIL: wake did not submit with send-key enter" >&2; exit 1; }
[ "$(mapfile_calls | wc -l | tr -d ' ')" = 4 ] || { echo "FAIL: unexpected extra Rex calls" >&2; cat "$REX_STUB_LOG" >&2; exit 1; }
[ "$(cat "$REX_STUB_STDIN")" = "[crew rexcrew] rex injector probe" ] || { echo "FAIL: Rex payload is not one framed line on stdin" >&2; exit 1; }
grep -q 'text-delivery only' "$tmp/rex.out" || { echo "FAIL: Rex wake did not state that acceptance is unconfirmed" >&2; exit 1; }
# The recorded endpoint reaches the CLI as -S (verified against the real CLI:
# the REX_SERVER environment variable is NOT a server selector).
[ "$(sed -n '1p' "$REX_STUB_LOG" | cut -d'|' -f1)" = "unix:///tmp/rex-stub.sock" ] || { echo "FAIL: registered endpoint did not reach the Rex CLI as -S" >&2; cat "$REX_STUB_LOG" >&2; exit 1; }
echo "rex-injector OK"

echo "== 7. a Rex target proven not to be an agent is refused =="
clear_env
stub_rex
export REX_BLOCK=block:abcdef REX_SERVER=unix:///tmp/rex-stub.sock REX_STUB_STATE=none
export REX_STUB_LOG="$tmp/rex-none.log" REX_STUB_STDIN="$tmp/rex-none.stdin"
mkcrew rexnone rex block:abcdef
printf 'schema=ak-primary.v2\nbackend=rex\nsession=session:1\ntarget=block:abcdef\nendpoint=unix:///tmp/rex-stub.sock\ninject=1\n' >"$tmp/.agent-kit/primary"
set +e
out=$(run "$AK" crew-report rexnone "nvim report probe" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: non-agent Rex target exited 0" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'not a live agent' || { echo "FAIL: no non-agent Rex error" >&2; exit 1; }
[ "$(grep -c 'send' "$REX_STUB_LOG" || true)" = 0 ] || { echo "FAIL: text was typed into a non-agent Rex block" >&2; exit 1; }
grep -q '^undelivered_at=' "$tmp/.agent-kit/crew/rexnone/state" || { echo "FAIL: undelivered_at not recorded for the Rex refusal" >&2; exit 1; }
echo "rex-non-agent-refusal OK"

echo "== 7b. a Rex target that reports NO program status is refused =="
clear_env
stub_rex
export REX_BLOCK=block:abcdef REX_SERVER=unix:///tmp/rex-stub.sock REX_STUB_STATE=empty
export REX_STUB_LOG="$tmp/rex-norec.log" REX_STUB_STDIN="$tmp/rex-norec.stdin"
mkcrew rexnorec rex block:abcdef
printf 'schema=ak-primary.v2\nbackend=rex\nsession=session:1\ntarget=block:abcdef\nendpoint=unix:///tmp/rex-stub.sock\ninject=1\n' >"$tmp/.agent-kit/primary"
set +e
out=$(run "$AK" crew-report rexnorec "shell report probe" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: empty program_status exited 0" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'not a live agent' || { echo "FAIL: no empty-record refusal error" >&2; exit 1; }
[ "$(grep -c 'send' "$REX_STUB_LOG" || true)" = 0 ] || { echo "FAIL: text was typed into a block with no agent record" >&2; exit 1; }
grep -q '^undelivered_at=' "$tmp/.agent-kit/crew/rexnorec/state" || { echo "FAIL: undelivered_at not recorded for the empty-record refusal" >&2; exit 1; }
echo "rex-no-status-refusal OK"

echo "== 8. a Rex target that no longer resolves fails without typing =="
clear_env
stub_rex
export REX_BLOCK=block:gone REX_SERVER=unix:///tmp/rex-stub.sock REX_STUB_MISSING=1
export REX_STUB_LOG="$tmp/rex-gone.log" REX_STUB_STDIN="$tmp/rex-gone.stdin"
mkcrew rexgone rex block:gone
printf 'schema=ak-primary.v2\nbackend=rex\nsession=session:1\ntarget=block:gone\nendpoint=unix:///tmp/rex-stub.sock\ninject=1\n' >"$tmp/.agent-kit/primary"
set +e
out=$(run "$AK" crew-report rexgone "stale rex report" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: stale Rex target exited 0" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'no longer exists' || { echo "FAIL: no stale-target error" >&2; exit 1; }
[ "$(grep -c 'send' "$REX_STUB_LOG" || true)" = 0 ] || { echo "FAIL: text was typed at an unresolvable block" >&2; exit 1; }
grep -q '^undelivered_at=' "$tmp/.agent-kit/crew/rexgone/state" || { echo "FAIL: undelivered_at not recorded for a stale Rex target" >&2; exit 1; }
echo "rex-stale-target OK"

echo "== 9. crew-spawn refuses to spawn into a runtime the caller cannot see =="
clear_env
stub_herdr
set +e
out=$(run env REX_BLOCK=block:abcdef AK_BACKEND=herdr "$AK" crew-spawn guard-probe "should not spawn" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: crew-spawn succeeded from a Rex block into herdr" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'cannot see' || { echo "FAIL: no invisible-crew error" >&2; exit 1; }
[ ! -e "$tmp/.agent-kit/crew/guard-probe" ] || { echo "FAIL: refused spawn still created crew state" >&2; exit 1; }
[ ! -e "$tmp/.agent-kit/worktrees/guard-probe" ] || { echo "FAIL: refused spawn still created a worktree" >&2; exit 1; }
set +e
out=$(run env HC_TERMINAL_ID=t1 AK_BACKEND=herdr "$AK" crew-spawn guard-probe2 "should not spawn" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || { echo "FAIL: crew-spawn succeeded from an hc terminal into herdr" >&2; exit 1; }
printf '%s\n' "$out" | grep -q 'cannot see' || { echo "FAIL: no invisible-crew error for the hc caller" >&2; exit 1; }
echo "spawn-guard OK"

echo "== 10. live hc: spawn, delivery, status, wake, cleanup =="
if ! command -v hc >/dev/null 2>&1; then
    echo "hc not installed; skipping the live block"
else
    clear_env
    HC_SESSION="akwslive$$"
    export HC_SESSION AK_BACKEND=hc AK_CREW_COMMAND="sh -c 'sleep 120'" \
        AK_CREW_READY_TIMEOUT=1500 AK_CREW_STARTUP_TIMEOUT=20000
    live_cleanup() {
        for t in $(hc ls --all --json 2>/dev/null | jq -r '.terminals[]?.address // empty' 2>/dev/null); do
            hc kill "$t" >/dev/null 2>&1 || true
            hc rm "$t" >/dev/null 2>&1 || true
        done
        hc server stop --json >/dev/null 2>&1 || true
        rm -rf "$HOME/.local/state/herdr-core/$HC_SESSION"
    }
    trap 'live_cleanup; cleanup' EXIT HUP INT TERM
    run "$AK" crew-spawn live-probe "live hc spawn probe" >"$tmp/live.out" 2>&1 || {
        echo "FAIL: hc crew-spawn failed" >&2
        cat "$tmp/live.out" >&2
        exit 1
    }
    lmeta="$tmp/.agent-kit/crew/live-probe/meta"
    grep -qx 'backend=hc' "$lmeta" || { echo "FAIL: spawn did not record backend=hc" >&2; exit 1; }
    lblock=$(awk -F= '$1=="term_block"{print $2}' "$lmeta")
    [ -n "$lblock" ] || { echo "FAIL: spawn did not record a term_block" >&2; exit 1; }
    [ "$(hc get "$lblock" --json | jq -r '.labels.crew // empty')" = live-probe ] || { echo "FAIL: crew label missing on the hc terminal" >&2; exit 1; }
    [ "$(hc get "$lblock" --json | jq -r '.state')" = live ] || { echo "FAIL: hc terminal is not live" >&2; exit 1; }
    # The startup prompt really landed in the crew's terminal.
    hc read --lines 40 "$lblock" | grep -q 'brief.md and begin' || { echo "FAIL: startup prompt did not reach the hc crew" >&2; exit 1; }
    # crew-status/peek read through the recorded backend.
    run "$AK" crew-status | awk -F'\t' '$1=="live-probe"{print $3}' | grep -qx 'unknown' || { echo "FAIL: crew-status did not probe the hc terminal" >&2; exit 1; }
    run "$AK" crew-peek live-probe 20 | grep -q 'brief.md and begin' || { echo "FAIL: crew-peek did not read the hc terminal" >&2; exit 1; }
    # Wake through an hc primary registration: the text must arrive, and
    # acceptance must be reported as unconfirmed (a plain program has no
    # status), never as a confirmed turn.
    printf 'schema=ak-primary.v2\nbackend=hc\nsession=\ntarget=%s\ninject=1\n' "$lblock" >"$tmp/.agent-kit/primary"
    set +e
    wout=$(run "$AK" crew-report live-probe "live hc wake probe" 2>&1)
    wrc=$?
    set -e
    [ "$wrc" -ne 0 ] || { echo "FAIL: unconfirmable hc wake exited 0" >&2; exit 1; }
    printf '%s\n' "$wout" | grep -q 'not confirmed accepted' || { echo "FAIL: no unconfirmed-acceptance error" >&2; exit 1; }
    grep -q '^undelivered_at=' "$tmp/.agent-kit/crew/live-probe/state" || { echo "FAIL: undelivered_at not recorded for the unconfirmed hc wake" >&2; exit 1; }
    hc read --lines 60 "$lblock" | grep -q '\[crew live-probe\] live hc wake probe' || { echo "FAIL: hc wake text never reached the terminal" >&2; exit 1; }
    # Finish closes the hc terminal through kill/rm.
    run "$AK" crew-finish live-probe >"$tmp/finish.out" 2>&1 || {
        echo "FAIL: crew-finish failed for an hc crew" >&2
        cat "$tmp/finish.out" >&2
        exit 1
    }
    hc get "$lblock" >/dev/null 2>&1 && { echo "FAIL: hc terminal still resolves after crew-finish" >&2; exit 1; }
    [ "$(hc ls --all --json | jq '.terminals | length')" = 0 ] || { echo "FAIL: scratch hc core still holds terminals" >&2; exit 1; }
    live_cleanup
    echo "live-hc-cycle OK"
fi

echo "wake-seam self-test: PASS"
