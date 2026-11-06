# Push reporting model

Crew reporting is push-first, not poll-first.

## Setup

Run this once from the primary agent's own terminal:

```sh
ak primary-set
```

This records where the primary lives so crew reports can wake it. By default crew reports wake the primary by sending the report message into the registered agent. This avoids a blocking wait loop while still letting crews trigger the next primary-agent turn. `primary-set` validates explicit targets and refuses known crew slugs/targets so a crew cannot accidentally register itself as the primary.

If you want inbox/notification-only behavior, opt out:

```sh
ak primary-set --notify-only
```

`--allow-inject` is still accepted for older habits, but wakeup is now the default.

Inspect it with:

```sh
ak primary-show
```

## Crew handback

When a crew is ready to hand back, the preferred command — runnable from inside the worker's own worktree — is:

```sh
ak done <<'AK_MESSAGE'
summary, changed files, checks, blockers
AK_MESSAGE
```

`ak done` resolves the crew slug and primary repo from the worker role marker (`.agent-kit/role`), writes the report against the primary repo, appends the shared chat transcript, and wakes the primary using the current `.agent-kit/primary` registration. `ak reply` uses that same current registration for a mid-task question/status. The marker's spawn-time target and session are fallback values when no current registration exists; a current `inject=0` registration disables injection. Use the same quoted-heredoc form with `ak reply` for a mid-task question/status that wakes the primary without ending the task, and `ak chat` to read the transcript. `ak done` and `ak reply` also read stdin when called without arguments or with a single `-`. Prefer stdin for arbitrary text: inline double-quoted shell arguments execute backticks and `$(...)` before `ak` receives them.

The equivalent primary-repo-rooted command (used by older crews, or when running from the primary repo) is:

```sh
ak crew-report <slug> <message text...>
```

This is the primary-root form; worker-side handback should use `ak done` with stdin as shown above.

Both go through the same core. That command:

- writes `.agent-kit/crew/<slug>/report.md` (with a unique report id)
- appends `.agent-kit/inbox/<timestamp>-<id>-<slug>.md` (unique, never overwritten)
- transitions the authoritative lifecycle state `running -> reported` (idempotent for repeated reports; a `done` or `failed` crew rejects the report)
- shows a backend notification when available (`AK_NO_NOTIFY=1` disables it)
- wakes the registered primary by sending the framed summary to its target (`AK_NO_WAKE=1` disables this per command)

The wake goes through the backend seam in `ak`, which owns three things: the target must be **resolvable**, it must be **proven to be a live agent**, and the result must be **confirmed** where the backend can confirm it. Only an agent target is ever typed at.

Where an agent surface is available the summary is submitted as a full agent turn (`herdr agent prompt` on herdr 0.9, or legacy `herdr agent send` plus an explicit Enter on older herdr), then acceptance is confirmed by waiting for the agent to enter the `working` state within `AK_WAKE_ACCEPT_TIMEOUT` (default 8000ms). How each backend submits and what it can honestly confirm is backend-specific; `docs/roles-model.md` owns that split.

### Raw pane input is refused, not fallback

A wake must never type into a target that cannot be proven to be a live agent. ak used to do exactly that: when the agent probe returned `agent_not_found` it fell back to raw `pane send-text` + Enter and **returned success**. A stale registration pointed at a pane whose agent had gone away and whose program was `nvim` editing a terraform file in a staging checkout; `ak done` pasted the report into that buffer and exited 0. Nothing reached the primary, nothing recorded `undelivered_at`, and the failure was invisible except for a one-line `note:`.

So the fallback is now **opt-in and off by default**. With `AK_WAKE_RAW_FALLBACK=1` unset, a target that is not a live agent is a hard wake failure: ak prints an error naming the target and its probe status, returns non-zero, and the normal undelivered path records `undelivered_at` in the crew `state` file. No keystrokes go anywhere. Setting `AK_WAKE_RAW_FALLBACK=1` restores the old behaviour deliberately, with a warning printed first, for a genuinely non-agent pane the operator wants typed at.

The same rule applies to a registration that has a `target=` line but no value, or one whose target no longer resolves: `primary_notify`, `ak done`, and `ak reply` warn and record `undelivered_at` instead of silently skipping the wake. A stale registration is a broken wake path, not an absent one.

A wake is no longer fire-and-forget. `ak done` / `ak reply` / `crew-report` report a failed wake on stderr, exit non-zero, and record a single authoritative `undelivered_at=<ts>` in `.agent-kit/crew/<slug>/state` (last-wins, never duplicated) so the primary can discover the miss without watching stderr. The durable artifacts (`report.md`, inbox, `chat.log`, `state`) are always written **before** the wake is attempted, so a lost wake never loses a report. Failure messages stay distinct: "target is not a live agent" (refused, nothing typed), "no agent registered at target" (the raw fallback was explicitly enabled and the pane send failed), "submitted but not confirmed accepted" (the text and Enter reached the target but the agent did not enter `working` within `AK_WAKE_ACCEPT_TIMEOUT`), and "target not resolvable" (the recorded backend cannot find the target at all). Worker-authored text is flattened to one line and prefixed `[crew <slug>]` before it reaches the primary, so it can never masquerade as a user turn.

`AK_NO_WAKE=1` disables the wake for `ak done` / `ak reply` / `crew-report`; the artifacts are still written and those commands still exit 0. `AK_NO_NOTIFY=1` disables the backend notification. `AK_WAKE_RAW_FALLBACK=1` allows raw pane input into a target that is not a live agent, and is the only way to get that behaviour.

A mid-task note that must not end the crew is recorded with `ak crew-report --note <slug> "..."`: it appends to the crew `notes.md` and the chat transcript without flipping lifecycle state or waking the primary.

If no primary is registered at all, the command still writes the report and inbox entry and exits 0; there is simply no wake to attempt. A registration file that exists but names no resolvable target is different: that is a broken wake path and it is reported and recorded as undelivered.

## Cleanup remains separate

Reporting does not clean up the worktree. The primary still reviews and then runs:

```sh
ak crew-finish <slug>
```

`crew-finish` refuses dirty worktrees, preserving safety.
