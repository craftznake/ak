# agent-kit

Personal portable agent instructions and lightweight workflow helpers for Claude Code, Pi, opencode, and any agent that reads `AGENTS.md`.

This is intentionally a **small Firstmate-inspired workflow**. It keeps the parts that fit a deterministic software-engineering setup:

- one primary agent you chat with that self-detects its role (primary vs worker)
- a primary that coordinates multiple crews (workers) in isolated VCS workspaces (`jj workspace` for jj repos, git worktrees for git repos)
- push-only crew messaging: durable inbox/report files plus a wake that is verified
  before it is typed and confirmed after it lands (no daemon, no polling)
- one swappable terminal driver behind a single function, so crews stay visible
- a backend-dev loop: research -> plan -> approve -> implement -> test -> notify
- Lavish-powered interactive planning for architectural/big changes
- explicit safety boundaries instead of hidden autonomy

## Layout

- `shared.md` - source-of-truth behavior for agents
- `AGENTS.md` - repo entrypoint that imports `shared.md`
- `claude.md` - Claude Code entrypoint
- `pi.md` - Pi entrypoint
- `opencode.md` - opencode entrypoint
- `extensions/pi/ak-context-file-imports.ts` - Pi extension that expands `@*.md` imports from loaded context files into the system prompt
- `bin/ak` - the crew tool: one primary, N mates, push only (500 lines of sh)
- `docs/ak.md` - the ak model, its six commands, its two push proofs, and the transport swap
- `docs/onboarding.md` - setup on this machine, other machines, and per repo
- `extensions/pi/ak-phase-status.ts` - Pi extension that renders the current role/phase in the primary session
- `.agents/skills/lavish/` - local Lavish skill prompt
- `.agents/skills/obsidian/` - read/search/create/update Obsidian notes via the `obsidian` CLI

## Install

```sh
./install.sh
```

The script:

- symlinks `claude.md` to `~/.claude/CLAUDE.md`
- symlinks `pi.md` to `~/.pi/agent/AGENTS.md`
- symlinks `shared.md` beside those entrypoints for relative imports
- symlinks the Pi `ak-context-file-imports` extension to expand `@shared.md`-style context imports
- symlinks `ak` to `~/.local/ak`
- adds an idempotent `~/.local/bin` PATH block to the active shell's startup file when that file is writable
- creates or updates an opencode config so it includes this repo's `opencode.md` in `instructions`
- symlinks every skill in `.agents/skills/` into `~/.claude/skills/` and `~/.pi/agent/skills/`

Existing non-symlink install targets are moved to `*.agent-kit-backup.*` before the symlink is installed.

If opencode already has a config, `install.sh` will add this repo's `opencode.md` to its `instructions` array while preserving existing providers, plugins, and permissions.

## Onboarding

See `docs/onboarding.md` for global, per-machine, and per-repo setup.

Short version:

```sh
git clone <your-agent-kit-repo-url> ~/agent-kit
cd ~/agent-kit
./install.sh
```

## Daily workflow

`ak` is push-only: one primary agent, mates in isolated worktrees, files under
`.ak/` as the record, and a push as the doorbell. There is no daemon, no watcher
and no polling loop. Read `docs/ak.md` for the model and the two proofs that
make a push safe.

Primary side, in a work repo:

```sh
ak primary <target>                  # bind the wake target
ak spawn fix-login brief.md          # worktree + agent + brief delivered
ak send fix-login "also cover the retry path"
ak ls                                # state, unread, undelivered, unconfirmed
ak read fix-login                    # report + unread inbox + live status
```

Mate side, inside the worktree `ak spawn` created:

```sh
# handle the message in .ak/crew/<name>/inbox/NNN.md, then ack it:
mv .ak/crew/fix-login/inbox/003.md .ak/crew/fix-login/inbox/handled/
ak done <<'AK_MESSAGE'               # report + wake the primary
fixed the flaky wait, added a regression test, suite green
AK_MESSAGE
```

A mate never polls: it does a turn, stops, and is woken by the next push.

For interactive planning:

```sh
mkdir -p .lavish
# agent writes .lavish/plan.html
ak lavish .lavish/plan.html
npx -y lavish-axi poll .lavish/plan.html
```

## Design influences

Researched inspirations:

- `kunchenguid/firstmate`: agent distro, visible crew, Herdr backend, isolated workspaces, explicit project modes, strong safety boundaries.
- `kunchenguid/lavish-axi`: local-first HTML review loop, annotation/polling workflow, visual plans and reports.

This repo keeps a smaller personal setup suitable for a software engineer who wants deterministic, inspectable work with one primary agent and visible crews rather than a full autonomous fleet manager.
