---
name: crew-delegation
description: Use when the primary agent has decided a task is too massive to do in one pass or needs several tracks running at once, and wants to delegate to crews working in isolated worktrees through ak. Most work should be done directly; check this skill before spawning, not instead of working.
argument-hint: <user request to delegate>
---

# Crew delegation

Act as the primary agent. The user should talk to one agent; you decide whether to delegate. `docs/ak.md` owns the tool, its six commands and its push proofs; this skill owns the escalation procedure.

## When to delegate

Do the work yourself by default. Spawn a crew only when the work is genuinely massive (bigger than you can hold in one pass) or needs several tracks running at the same time: parallel independent investigations, independent large changes, a long-running build/test loop you want to keep working past, or a risky change that deserves its own worktree.

Do not spawn for normal single-threaded work - a bug fix, a small feature, a refactor, docs, a test fix, or a short investigation. Delegation costs a worktree, a brief, a wake, a round trip and a review; it has to buy more than it costs.

## Common rationalizations

These thoughts mean STOP - you are about to over-delegate:

| Excuse | Reality |
|--------|---------|
| "This is big, better spawn a crew" | Big but single-threaded work is yours. Break it into steps, not agents. |
| "A crew can investigate while I do other things" | Only if you actually have a second independent track. Otherwise you idle and still review the patch. |
| "Delegation keeps my context clean" | It also keeps the work away from you; you still own full review of the diff. |
| "A second pair of eyes is always better" | Review is a step, not a crew. Only spawn for review when the review itself is large and independent. |
| "I will just spawn it to be safe" | Spawning is not free: brief, wake proof, round trip, worktree cleanup. Do it yourself. |

## Choose the worker

`AK_AGENT` selects the agent command `ak spawn` runs (default `pi`). Pick the lightest sufficient one, state the intended capability level in the brief, and escalate only when the work earns it.

- cheap/fast: mechanical edits, docs, grep-based research, simple test fixes, formatting, rote migrations
- mid: normal feature work, moderate debugging, cross-file edits, test stabilization
- strong: ambiguous root-cause analysis, architecture, risky refactors, security-sensitive work, final synthesis and review

| Task type | Tier | Examples |
|-----------|------|----------|
| Mechanical / 1-2 files with a complete spec | cheap | Rename a symbol, update a doc, fix a linter warning |
| Multi-file with integration | mid | Cross-cutting refactor, test stabilization, moderate feature work |
| Architecture, design judgment, ambiguous root-cause, security | strong | System design, root-cause debugging, auth changes, report review |

## Bind, then spawn

Bind where handbacks should wake you, once per repo:

```sh
ak primary <target>
```

Write the brief to a file, then spawn the crew:

```sh
ak spawn fix-login brief.md
AK_AGENT='pi --model <model>' ak spawn fix-login brief.md
```

`ak spawn` creates the worktree (`jj workspace` in a jj repo, otherwise a git worktree on `ak/<name>`), starts the agent through a login and interactive shell, waits for it to be a live agent, and delivers the brief as its first task. It refuses a brief with no acceptance criteria, and it exits non-zero and marks the crew `spawn-failed` if the brief never lands.

## The brief

A brief is the crew's whole context. Include:

- objective, and why it matters
- repository and worktree context: work only in the worktree `ak spawn` created
- scope: the files and areas in play, and explicitly what is out
- constraints: no new dependencies, no commits and no merges, no destructive commands, preserve unowned edits, do not touch `<paths>`
- acceptance criteria: what "done" means, in terms a reviewer can check
- style examples: the specific file, function or helper to imitate, plus naming and comment conventions
- checks to run and the required outcome, current baseline included
- the capability level you picked and why it is sufficient
- the handback format

Template:

```md
# Task: <name>

<objective and why>

## Scope
- in: <files/areas>
- out: <files/areas> - do not touch

## Constraints
- work only in this worktree; no new dependencies; no commits, merges or pushes
- match the existing prose/code voice in <example file>

## Acceptance criteria
- <checkable statement>
- <checkable statement>

## Checks
- `<command>` (baseline: <n> passing)

## Handback
`ak done <<'AK_MESSAGE'` with summary, files changed, checks, blockers; then stop.
```

Be explicit when the deliverable is prose: name the file, the audience, and one paragraph that shows the desired voice.

## While a crew is running

- **Event-driven, never polling.** After spawning, do independent useful work and wait for the report. Do not poll the dashboard, read transcripts, or watch terminals to see whether the crew is done.
- **Follow up with `ak send`.** If something needs changing, send one concrete message to the crew that already has the context - what is wrong, what done looks like, and a request to hand back again. Use stdin for text with backticks or `$()`:

  ```sh
  ak send fix-login <<'AK_MESSAGE'
  cover the retry path too; the test must fail before your fix and pass after
  AK_MESSAGE
  ```

- **Never spawn a duplicate crew** for a task that is already running; re-brief the existing one.
- **A wake is not a delivery.** If `ak send` or `ak spawn` reports `undelivered` or `unconfirmed`, fix the binding or transport and send again - do not assume the crew saw it.
- `ak ls` and `ak read <name>` answer concrete questions (state, unread, undelivered, unconfirmed, live status); they are not a waiting loop.

## Review the patch

A report is a claim; the patch is the work.

1. Read the actual diff, not just the summary.
2. Check each acceptance criterion against the diff.
3. Compare style, naming, helper patterns and error handling with the surrounding code and the examples you gave.
4. Run the narrow checks yourself when they are cheap.
5. If anything fails, send one focused follow-up naming the gap and the criterion it breaks, and ask for the handback again.

A report whose work cannot be located or reviewed is not a handback.

## Close out

- Report the outcome to the user: what changed, checks run, residual risk, and any decision you need from them.
- Merging, deleting a worktree, or discarding a change is the user's explicit decision. A crew never merges, and neither do you on your own initiative.
- Note follow-ups separately instead of silently folding them into the crew's patch.

## Reporting style

Tell the user what you did, and why you split anything out. Stay concise. Surface outcomes, blockers, decisions and risk. Do not expose routine terminal mechanics unless they matter.
