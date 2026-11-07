# Roles model

Every agent-kit session is either the **primary** (the one agent you chat with) or a **worker** (a crew agent spawned by the primary in its own worktree). A session self-detects its role; you do not pass a flag.

## Role detection

Run this first in any session:

```sh
ak role        # prints "primary" or "worker"
ak whoami      # verbose: role, slug, primary target, backend, phase
```

Detection rule:

- A checkout is a **worker** iff it has a worker role marker at `<repo_root>/.agent-kit/role` containing `role=worker`.
- Otherwise the session is the **primary** by default. Nothing to set — unset means primary.

The marker is written by `ak crew-spawn` into the crew's isolated worktree, so a crew agent that runs `ak role` from its own working directory correctly reports `worker`, while the top-level checkout you chat in reports `primary`.

`.agent-kit/` is gitignored (both git worktrees and jj workspaces honor the tracked `.gitignore`), so the marker never makes a worktree look dirty and never blocks `crew-finish`.

### Worker marker fields

`<worktree>/.agent-kit/role`:

```
role=worker
slug=<crew slug>
primary_repo=<absolute path to the primary repo>
primary_session=<backend session, e.g. default; empty under hc>
primary_target=<backend target of the primary, e.g. w0:p4, block:<uuid>, t7>
primary_backend=<rex|hc|herdr>
primary_endpoint=<backend endpoint when it has one, else empty>
created_at=<UTC timestamp>
```

These let a worker find and wake the primary from its own cwd without knowing anything else. The marker's target/session/backend are a fallback: a current `.agent-kit/primary` registration always wins, and `inject=0` there disables injection.

## Session role bootstrap

On the first substantive turn:

1. Run `ak role`.
2. If **primary** and not yet registered for this repo/session, run `ak primary-set` (see `docs/reporting-model.md`).
3. If **worker**, read your brief at `.agent-kit/crew/<slug>/brief.md`, follow the worker contract, and when finished send the summary safely on stdin: `ak done <<'AK_MESSAGE'`, the summary, then `AK_MESSAGE` on its own line. The same form works for `ak reply`. This preserves arbitrary markdown; avoid inline double-quoted backticks or `$()` because the worker's shell evaluates them before `ak` receives the argument.

## Primary/worker chatbox

Primary and workers share a durable per-crew transcript at `.agent-kit/crew/<slug>/chat.log` (lines of `who\ttimestamp\tmessage`).

- Primary → worker: `ak crew-send <slug> "<message>"` writes a durable inbox record and rings the worker's doorbell (see `docs/delivery-protocol.md`).
- Worker → primary, mid-task: `ak reply <<'AK_MESSAGE'` followed by the message and a closing `AK_MESSAGE` line (logs it and wakes the primary; run from the worktree).
- Worker → primary, completion: `ak done <<'AK_MESSAGE'` followed by the summary and a closing `AK_MESSAGE` line (writes the report, logs it, wakes the primary). No-argument `ak done`/`ak reply` reads stdin too; a single `-` explicitly selects stdin.
- Worker acknowledges a steering message: `ak ack [<seq>]` (moves the inbox record to `handled/`; the move is the ack).
- Read the transcript: `ak chat <slug> [lines]` as primary, or just `ak chat` as a worker (it resolves its own slug).

`ak reply` and `ak done` resolve the primary from the worker role marker, so they work from inside the worktree without extra arguments. Use stdin (preferably a quoted heredoc) whenever text may contain shell metacharacters; a quoted heredoc passes backticks, dollar signs, and newlines literally. `ak done` is the canonical worker handback; `ak crew-report <slug> "<summary>"` is the documented equivalent for the primary repo root, and both run the same core and write the same artifacts.

## Backend

There are two different questions here, and conflating them is what breaks mixed setups.

**Where crews run** (`backend_*` in `ak`): one of `hc` (herdr-core) or `herdr` (legacy). Selected by `AK_BACKEND`, else auto-detected from `HC_TERMINAL_ID` → `hc`, else `HERDR_PANE_ID` → `herdr`, else the legacy `herdr` default. It is recorded per crew in `meta` as `backend=`, so a crew spawned under one runtime is still peeked, steered, and finished through that same runtime after the default changes; `crew_term_field` reads the generic `term_session`/`term_window`/`term_block` fields and falls back to `herdr_session`/`herdr_tab`/`herdr_pane` for metas written before them. An unknown `AK_BACKEND` fails with a clear error instead of guessing. `ak crew-spawn` refuses to spawn into a runtime the caller is not inside (a Rex block or an hc terminal cannot see a Herdr tab), because that silent-green spawn is worse than a failure.

**Where the primary lives** (`primary_wake`): `rex`, `hc`, or `herdr`, read from `.agent-kit/primary` (`backend=`, written by `ak primary-set`). The primary is not a crew, so its backend never comes from `AK_BACKEND` or from a crew's meta. `primary-set` with no arguments self-registers from the environment: `HC_TERMINAL_ID` under hc, `REX_BLOCK` (+ `REX_SESSION`, `REX_SERVER`) in a Rex block, otherwise the current Herdr pane. Registration is `schema=ak-primary.v2` with `backend=`, `target=`, `endpoint=`, `inject=`, `session_id=`, `pi_session=`, and `registered_at=`; a v1 file is read as `backend=herdr`, so it keeps working unchanged.

Wake confirmation differs per backend and is reported honestly. herdr submits through its agent surface and waits for the agent to enter `working`. hc pastes and submits in one `hc send` and confirms from its OSC status; a `blocked` hc target is escalated rather than forced, since hc refuses a send to it without `--force`. A Rex block exposes `program_status` but no turn-acceptance signal, so ak uses it only to prove the target *is* an agent (a block with no program-status record - a shell, an editor - is refused exactly like the herdr raw-pane case) and then wakes with `rex send` + `rex send-key enter`, recording the result as text-delivery-only. A recorded `endpoint=` is passed to the CLI as `rex -S <endpoint>` with autostart disabled; the `REX_SERVER` environment variable is not a server selector. No backend falls back to typing into a target that cannot be proven to be an agent (`AK_WAKE_RAW_FALLBACK=1` opts in explicitly; see `docs/reporting-model.md`).
