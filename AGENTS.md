@shared.md

## ak

This repository is the portable source of truth for the user's agent workflow instructions and for the `ak` crew tool, so the same contract travels to Pi, Claude Code, opencode and any other agent that reads `AGENTS.md`.

Treat `docs/` as operational spec files. Read the owning doc before changing delegation, reporting, supervision, safety, onboarding, or deterministic workflow behavior.

- `docs/ak.md` - the ak model: files as the record, the six commands, the two push proofs, and the transport swap.
- `docs/onboarding.md` - setup on a machine, `ak` on PATH, binding a primary, and the first crew.

`bin/ak` is the tool itself; `tests/test-ak.sh` is hermetic and must stay green.
