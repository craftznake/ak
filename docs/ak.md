# ak

`ak` is a small, push-based crew tool: one primary agent, N mates (crews), and
files on disk as the only source of truth. Seven hundred lines of POSIX sh, one
terminal driver, readable in ten minutes. Its whole design is about never
reporting a wrong wake as a right one.

Requires `sh`, `awk`, `jq`, and `hc` - the terminal driver; `ak spawn` also
needs `jj` (in a jj repo) or `git`.

## The model

- **The primary** is the agent you talk to: it spawns mates, reads reports, decides.
- **A mate** is an agent in its own worktree with its own brief. It does a turn
  and stops.
- **Files are the record.** Messages, reports, state and events live under `.ak/`
  and outlive a dead terminal, a restarted agent, or a closed laptop.
- **A push is the doorbell.** `ak` types one line into the target agent. It never
  asks the target to check anything, and it never waits for work.

```
.ak/primary                 the primary's wake target (one line)
.ak/crew/<name>/brief.md    the task, written by `ak spawn`
.ak/crew/<name>/inbox/      NNN.md messages, monotonic; handled/ = acknowledged
.ak/crew/<name>/report.md   written by `ak done`
.ak/crew/<name>/meta        name, worktree, target, state, started_at, agent
.ak/crew/<name>/log         append-only: <ts> <event> <detail>
.ak/worktrees/<name>        the mate's isolated checkout
```

Add `.ak/` and `.ak-crew` to the repo's `.gitignore`; this repo already does.

## The seven commands

```
ak primary [<target>]         bind (or print) the primary's wake target
ak spawn <name> <brief-file>  new worktree + agent, then deliver the brief
ak send <name> <text...>      durable inbox message, then push it
ak done [<text...>]           write report.md, then push it to the primary
ak ls                         crew dashboard
ak read <name>                report + unread inbox + live status
ak prune <name>... [--force] [--dry-run]
                              delete a crew's workspace and record
```

`ak send` and `ak done` read their text from stdin when given no arguments, so
quote-heavy messages go in a quoted heredoc:

```sh
ak done <<'AK_MESSAGE'
fixed the flaky wait; suite green
files: tests/test-login.sh
AK_MESSAGE
```

**Ack is a move.** `ak send` writes `.ak/crew/<name>/inbox/NNN.md` and pushes a
one-line pointer at it. The mate handles it and moves the file:

```sh
mv .ak/crew/<name>/inbox/003.md .ak/crew/<name>/inbox/handled/
```

That move is the acknowledgement - there is no `ak ack`, because a command that
only does `mv` is not worth an eighth verb. Ids come from the highest id ever
written (handled ones included) and are created with `set -C`, so they are
monotonic and two senders cannot take the same one.

`ak ls` reads files only, never a terminal:

```
CREW               STATE         UNREAD  UNDLV  UNC  AGE   FLAGS
ak-min             running       1       0      0    2m    unacked
old-mate           spawn-failed  0       0      0    -     spawn-failed
```

Flags: `bad-transport:<value>` (the driver the crew would wake with is not
`hc`/`none`, so it cannot be pushed to), `spawn-failed`, `undelivered` (the push
never reached an agent), `unconfirmed` (typed, but the agent never visibly
reacted), `unacked` (an unread message older than `AK_ACK_GRACE_SECS`, default
600).

`ak prune` deletes a crew's `.ak/crew/<name>/` and its workspace. It is the only
verb that deletes, so it refuses by default while the crew's state is `running`
and its target proves live, while its worktree holds uncommitted changes, or
while its inbox holds a message not moved to `handled/`. `--force` skips those
three gates and only those; the worktree it deletes must be the crew's own
`.ak/worktrees/<name>`, whatever `meta` says. It closes the crew's pane first,
tolerating a pane that is already dead, then forgets the workspace, removes the
worktree, and removes the record last so a partial failure leaves a crew to
retry. `--dry-run` prints what it would do and changes nothing.

## The two proofs that make push safe

**1. Verify before push.** Before typing, `ak` proves the target is a live agent
from the program's own machine-readable status record. A live terminal is not
enough: ak once typed a crew report into an nvim buffer editing terraform in a
staging checkout and reported success. If the target cannot be proven, `ak`
types nothing, keeps the message with `state=undelivered` in its header, logs
`undelivered`, prints an error naming the target and why, and exits non-zero.

**2. Confirm after push.** After typing, `ak` waits a bounded moment for the
agent's state to change and records `delivered` only when it does. A push that
produced no visible reaction is recorded as `unconfirmed` - reported as exactly
that, flagged in `ak ls`, and never called delivered. `ak done` exits 0 there
(the report is durable either way); `ak spawn` does not, because a crew sitting
idle without its brief is the silent-green failure this tool exists to prevent,
so an unconfirmed brief marks the crew `spawn-failed` and exits non-zero.

## Transport

One function, `ak_transport`, is the only place `ak` knows a terminal tool
exists. `AK_TRANSPORT` picks it:

| `AK_TRANSPORT` | probe | send | spawn | close |
| --- | --- | --- | --- | --- |
| `hc` (default) | `hc get <t> --json`: live, with a status record carrying an `app` | `hc send <t> <text>` (pastes and submits) | `hc run --bg --name ak-<name> ... -- <shell> -lic <agent>` | `hc kill <t>`, then `hc rm <t>` |
| `none` | nothing to prove | nothing | nothing: files are written and reported as "no transport" | nothing: no pane was opened |

Everything else in `ak` is files and text. `hc` is the driver a real crew runs
on; `none` writes the record and wakes nobody, which is what the tests and a
terminal-less machine need. Any other value is an unknown driver: the verbs
that push or spawn (`spawn`, `send`, `done`, binding `primary`) refuse it and do
nothing, while the read-only verbs (`ls`, `read`, `prune`) stay usable and
report it, so a stale `.ak/transport` or crew `meta` can be diagnosed and
cleaned up instead of deadlocking every command.

## Spawn

`ak spawn <name> <brief-file>` creates one isolated workspace (`jj workspace`
when the repo has `.jj`, otherwise `git worktree` on `ak/<name>`), writes
`brief.md` with a working contract appended, records `meta`, starts the agent,
waits for it to be a live agent (a bounded readiness handshake, not a polling
loop), and pushes the brief. A brief must state its acceptance criteria or
`ak spawn` refuses it.

The agent is started through a **login and interactive shell**:

```sh
$SHELL -lic "$AK_AGENT"     # AK_AGENT defaults to pi
```

That is load-bearing, not decoration: without the login shell the agent never
sees the API keys from the profile and dies with `No API key found for the
selected model`.

## Mates never poll

A mate does a turn, then stops. It does not poll, sleep-wait, watch files, or
ask whether there is work: the next push wakes it. Every brief `ak spawn` writes
says so, because that rule belongs in the brief text, not in a daemon.

`ak` has no daemon, no watcher, no sleep-and-check loop, and no scheduler. Its
only waits are bounded and run once per action: the spawn readiness handshake
and the post-push confirmation.

## Environment

| variable | default | meaning |
| --- | --- | --- |
| `AK_TRANSPORT` | `hc` | terminal driver: `hc`, or `none` for write-only |
| `AK_PRIMARY` | - | overrides `.ak/primary` |
| `AK_CREW` | - | overrides the `.ak-crew` marker |
| `AK_ROOT` | - | overrides repo-root discovery |
| `AK_AGENT` | `pi` | agent command to spawn |
| `AK_SPAWN_SECS` | `60` | bounded readiness wait while spawning |
| `AK_CONFIRM_SECS` | `5` | bounded post-push confirmation wait |
| `AK_ACK_GRACE_SECS` | `600` | unacked-age flag threshold for `ak ls` |

## Tests

`tests/test-ak.sh` is hermetic: it puts a fake terminal driver first on `PATH`,
asserts that the fake is what ran, and covers durable send with monotonic ids,
ack, the verify-before-push refusal (asserting **nothing** was typed into a
non-agent target), undelivered marking, delivered vs unconfirmed, `ak done`
pushing to the bound primary, `ak ls` flags, both spawn handshakes, an unknown
transport (refused by the pushing verbs and do-nothing there, non-fatal and
flagged for `ls`, `read` and `prune`), and `ak
prune`: the three gates refusing and `--force` overriding each, `--dry-run`
changing nothing, an unknown crew, and a crew whose pane is already dead.
