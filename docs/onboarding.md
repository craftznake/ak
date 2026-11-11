# Onboarding

Use this repo either globally for your machine-wide agent behavior, or per repo when a project needs its own checked-in workflow. `docs/ak.md` is the reference for what the tool does; this file is how to get it running.

## Prerequisites

- `sh`, `awk`, `jq` - `bin/ak` needs nothing else
- `jj` if your repos are jj repos, otherwise `git` - `ak spawn` creates one isolated workspace per crew from whichever the repo uses
- a terminal driver for the transport: `hc` (default) - `AK_TRANSPORT=none` writes the files and wakes nobody
- your agent harnesses: Pi, Claude Code, opencode, etc.
- `node`/`npm`/`npx` if you want the Lavish review loop

## One machine, global default

Clone once:

```sh
git clone <your-ak-repo-url> ~/ak
cd ~/ak
./install.sh
```

Then restart your agent harnesses.

What `install.sh` does:

- symlinks `claude.md` to `~/.claude/CLAUDE.md`
- symlinks `shared.md` beside Claude's entrypoint for relative imports
- symlinks `pi.md` to `~/.pi/agent/AGENTS.md`
- symlinks `shared.md` beside Pi's entrypoint for relative imports
- symlinks the Pi extensions in `extensions/pi/` into `~/.pi/agent/extensions/`, notably `ak-context-file-imports.ts` so `@shared.md`-style imports are expanded into Pi's system prompt
- symlinks `bin/ak` to `~/.local/bin/ak`
- adds an idempotent `~/.local/bin` PATH block to the active shell's startup file when that file is writable
- creates or updates an opencode config so it includes this repo's `opencode.md` in `instructions`
- symlinks every skill in `.agents/skills/` into `~/.claude/skills/` and `~/.pi/agent/skills/`

Existing non-symlink install targets are moved to a timestamped backup path before the symlink is installed.

For opencode with an existing config, `install.sh` will merge this repo's `opencode.md` into its `instructions` array while preserving the rest of the config.

## Shell convenience

`install.sh` symlinks `ak` into `~/.local/bin` and appends a marked, idempotent PATH block for the active shell (`~/.zshrc`, `~/.bashrc`, fish `conf.d`, or `~/.profile`) when that block is not already installed and the startup file is writable.

After install, restart the shell or source the updated startup file, then confirm the tool is the one you just installed:

```sh
command -v ak
ak
```

`ak` with no arguments prints the usage block and exits 0. If your shell cannot see it yet, run `~/.local/bin/ak` by path until it can.

## Bind a primary, then spawn the first crew

You only need this when you delegate. Do normal work directly in your own checkout; bind a primary and spawn a crew when a task is massive or needs several tracks running at once.

From the repo you are working in:

```sh
ak primary <target>
```

`<target>` is where a crew's report should wake you: your agent's terminal address on `hc` - `t7`, `t1b`, or the name given at spawn, `ak-<crew>` - as `hc ls` shows it.

The binding is recorded in `.ak/primary` and the transport in `.ak/transport`, and `ak spawn` records `transport=` in each crew's `meta`, so a crew pushing from another terminal server environment uses the driver its primary was bound with. The transport is recorded, never inherited: an agent's environment comes from the terminal server, so an `AK_TRANSPORT` exported in the shell that ran `ak spawn` never reaches the crew. `ak primary` with no argument prints the current binding.

Write a brief, then spawn:

```sh
ak spawn fix-login brief.md
```

The brief must state its acceptance criteria - `ak spawn` refuses one without them. `ak spawn` creates the worktree, starts the agent through a login and interactive shell (so it inherits your API keys), waits for it to be a live agent, and delivers the brief as its first task. A crew that never received its brief is marked `spawn-failed` and the command exits non-zero.

At minimum a brief says: objective, scope, constraints, acceptance criteria, the style to match, what not to touch, and what must be checked.

## Watching crews

```sh
ak ls            # state, unread, undelivered, unconfirmed, age, flags
ak read fix-login # report + unread inbox + live status + last events
```

Files are the record, so both commands read state and never a terminal: `.ak/crew/<name>/{brief.md,inbox/,report.md,meta,log}`. A push is only the doorbell, and a push is reported as `delivered` or `unconfirmed` - never assumed.

Do not poll either command to see whether a crew is done. A crew does a turn, stops, and hands back with `ak done`, which writes `report.md` and wakes the primary; that wake is the signal.

## Per-repo setup

Use per-repo setup when you want the workflow to travel with a specific project.

### Option A: checked-in thin AGENTS.md

Create `AGENTS.md` in the project:

```md
# Project agent instructions

Follow the global agent workflow from ~/ak/shared.md.

Project-specific rules:

- Run the project's documented checks before handoff.
- Preserve unowned edits.
```

This is simple and portable, but each developer must have their own global install.

### Option B: vendor this repo as tooling

Add this repo as a submodule, subtree, or copied tools directory, for example:

```sh
git submodule add <your-ak-repo-url> tools/ak
```

Then project agents can use `tools/ak/bin/ak`, and the documented commands are the same ones.

## New machine checklist

1. Install prerequisites (see above).
2. Clone this repo.
3. Run `./install.sh`.
4. Restart harnesses and the shell, then check `command -v ak`.
5. In each active work repo, run `ak primary <target>`.
6. Add `.ak/` and `.ak-crew` to the repo's `.gitignore`.

## Notes

- `.ak/`, `.ak-crew` and `.lavish/` are local runtime state and should stay gitignored.
- The primary binding is per repo because it records the terminal target reports wake.
- Nothing in `ak` runs in the background: the only waits are bounded - the spawn readiness handshake and the post-push confirmation.
