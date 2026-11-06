# Rex migration

ak's terminal integration is Herdr-only. The user has moved the primary agent to Rex
(`rex`, the Superlogical Rex server CLI), so crew reporting, supervision, and spawn
currently break in ways that look like ordinary bugs rather than a missing backend.

This document maps every Herdr operation ak performs onto its Rex equivalent, names
the real gaps, and stages the migration. Nothing here is implemented: `bin/ak`,
`tests/`, `extensions/`, and the existing docs are unchanged. Every mapping below was
checked against the running Rex server with read-only commands (see [Evidence](#evidence)).

## Verdict

The port is close to a rename. Most of what ak needs already exists in Rex with the
same or better semantics, and the signal ak depends on most — a live agent state
machine — is already there as OSC 7501 `program_status`, whose vocabulary
(`idle`, `working`, `done`, `blocked`, `error`) is a superset of Herdr's five states.

Under the direct-Rex plan (shape A) two things are genuinely missing: a CLI-side desktop
notification, and any notion of a *named agent* (Rex addresses terminals, not agents). Both
have workarounds. Under the recommended runtime (hc) the second one stops being a gap at all —
`--name` and labels are native — which is one of the reasons the runtime section below
reorders the plan.

The one thing that is not a rename is ordering. **Wake is migration stage 1, not stage
4**, because the primary already runs inside Rex and every crew handback today is
undeliverable.

Everything below describes the **Rex seam (shape A)**: port the Herdr calls onto Rex one
for one. That remains the fallback and it remains necessary for the *view* half — the
primary lives in a Rex block, so Rex injection is load-bearing whatever else happens.
But it is probably not the right runtime seam. `hc` (herdr-core) matches ak's crew model
far more closely than Rex's session/window/block model does, so the recommended shape is
**C: hc as the agent runtime, Rex as the view, ak still owning the wake contract**. That
evaluation is next, and it is decision 0; the rest of the document is Plan A and stays
valid either way.

## Agent runtime: hc vs rex

The user proposed running crews under `hc` (herdr-core) instead of driving Rex directly.
This section evaluates that against Plan A.

### What hc is, and why the user's instinct is right

`/Users/dat.nguyen/.local/bin/hc` -> `herdr-core` **0.1.16**, a 6 MB headless core with its
own server, config (`~/.config/herdr-core/`), release channel (`hc update`) and an
OpenRPC schema (`hc schema`, 32 methods). It is *not* `herdr` **0.9.5** (the older
multiplexer) and it is not `herdr-app` **0.1.11** (the window). `hc --skill` says so
directly:

> The current manual for herdr-core's CLI, `hc`. It is not `herdr`, the older terminal
> multiplexer. [...] It does not arrange windows; use `herdr-app --skill` for that.

And `herdr-app --skill` states the same split from the other side:

> Herdr shows spaces, tabs and panes. herdr-core (`hc`) runs their terminals and keeps
> them alive when the window closes. Use `herdr-app` only to change what the person sees.
> For starting, reading, messaging, waiting on or cleaning up agents and programs, read
> `hc --skill` and use hc. Your terminal address is `$HC_TERMINAL_ID`; it is not a pane ID.

That is the decisive observation. **The user's existing stack is already runtime-versus-view,
and ak is coupled to the deprecated half.** ak drives `herdr agent get|list|send|prompt|wait`
— the *old multiplexer's* agent surface — while the herdr ecosystem's own manual tells
agents to use `hc` for exactly those operations and to use the app only for layout. So
Plan A would port ak onto a third stack (Rex's own PTYs), away from a runtime that already
models supervised child agents and already speaks the same OSC 7501 status protocol Rex
exposes.

### Shape C

```
   user ── Rex block ──> pi (the primary)
            │                │ ak crew-spawn / ak done
            │                ▼
            │          hc core ──> crew terminals (pi, one per crew)
            └── optional Rex block running `hc attach <crew>` to watch one
```

Two variants, and the difference is only where the primary process lives:

- **C'** (recommended): the primary stays pi-in-Rex. Crews run under hc. ak keeps its
  durable wake contract and wakes the primary with a thin Rex injector
  (`rex send -b` + `rex send-key -b enter`). hc is **runtime-only**.
- **C''**: the primary is also an hc terminal, viewed through a Rex block running
  `hc attach <primary>`. Then `hc send <primary>` is the wake channel and the Rex
  injector disappears — at the cost of changing how the user launches their agent.

### Fit: hc's vocabulary against ak's model

hc's own concepts are ak's: terminals that outlive the UI, parent/child relationships,
`working`/`blocked`/`error`/`exited`, "wait until none of my helpers is working",
`keep` for recovery, named terminals. Rex has sessions, windows and blocks, and no agent
concept at all. Taking the 17 operations from the [capability mapping](#capability-mapping)
and re-scoring them against hc, every confidence improves except the notification:

| # | Operation | hc | Change vs Plan A |
| --- | --- | --- | --- |
| 1 | self identity / registration | `$HC_TERMINAL_ID`, `hc get <t>` | 1:1, set in every terminal it spawns |
| 2 | target validation | `hc get <t>` (`not_found`, exit 3) | 1:1 |
| 3 | workspace/session container | none needed; `HC_SESSION` isolates a whole core | **disappears** |
| 4 | spawn a named worker | `hc run --bg --name <slug> --label crew=<slug> --cwd <wt> --keep` | 1:1, and the **name is the identity** |
| 5 | launch the harness | same call (argv after options) | 1:1 |
| 6 | named agent | `--name` + free-form `--label` | **gap closes** — ak's labelled-agent assumption is native |
| 7 | live status | `hc ls --json` / `hc get <t>` → `.status`, `.state` | **simpler** — one call for *all* crews |
| 8 | acceptance wait | `hc send --wait`, `hc wait <t>` | **simpler** — replaces ak's whole poll-and-re-press ladder |
| 9 | inject + submit | `hc send` pastes **and** presses Enter, `--if idle\|working`, `--force` for blocked | **simpler** — one call, no send/send-key split, no newline hazard |
| 10 | paste text | folded into `hc send` | merges |
| 11 | press Enter | folded into `hc send` | **disappears** |
| 12 | read / peek | `hc read --lines N` | 1:1 |
| 13 | desktop notification | none | same gap |
| 14 | close | `hc kill` then `hc rm` (or `--rm` at spawn) | 1:1 |
| 15 | per-session server | one core: `hc server status` | **disappears** |
| 16 | generation probes | `hc --version`, `hc schema` (OpenRPC) | **disappears** |
| 17 | marker text in a buffer | `hc read <t>` + grep | 1:1 |

Counted: **8 map one for one** (several to something strictly more capable — name as
identity, one call for every crew's status, a blocked-aware send), **3 collapse into a single
simpler call** (7, 8, 9), **1 merges** into `hc send` (10), **4 disappear entirely** (3, 11,
15, 16), and **1 remains a gap** (13, notifications). Plan A needed one invented abstraction
(named agents) and deleted nine herdr helpers; hc removes the invented abstraction as well,
deletes the same nine helpers, and deletes the acceptance ladder on top.

### What hc makes redundant, what must stay, what conflicts

ak's protocol has layers, and hc only competes with the transport of one of them.

| ak mechanism | hc equivalent | Verdict |
| --- | --- | --- |
| inject + submit + accept (send-text, send-keys, status poll, re-press loop, `AK_WAKE_ACCEPT_TIMEOUT`) | `hc send [--wait] [--if]` | **replaced** — delete the ladder, keep the return-code discipline |
| liveness / status poll | `hc get .status` / `.state`, `hc ls` | **replaced** |
| peek | `hc read` | **replaced** |
| close the tab | `hc kill` + `hc rm` | **replaced** |
| durable report (`report.md`, inbox records, `chat.log`, `state`, `undelivered_at`) | none — `doc.get/set` is versioned JSON, not a queue | **stays** (at-least-once + audit trail) |
| ack ladder, doorbell re-ring, escalation | none — `hc send` has no read receipt; a delivered paste is not an ack | **stays**, but each ring becomes one `hc send` |
| pending-reply correlation (`corr=`) | none | **stays** |
| `undelivered_at` | none | **stays**, with new reasons: `not_found` 3, `needs_target` 7, `blocked` 9, `finished` 11 |
| hc notes to the parent (`<hc from="t7">` typed into the parent agent) | native, on by default | **conflicts** — duplicate, unrecorded, and only exists when the parent is itself an hc agent |

The notes conflict is narrower than it looks, and the probe showed why: with a plain-shell
parent, hc typed **no** note after two children exited (one with code 3) — notes go to a
parent *agent*, which is what the manual says. So the hazard is not "hc corrupts a random
shell"; it is "hc types a second, unrecorded report into the primary's TUI" — exactly
duplicating the framed `[crew <slug>]` wake and bypassing the durable inbox. Mitigation:
spawn crews with `--no-notify` (and/or `--no-parent`) and keep ak's own wake contract. Do
not depend on hc notes for delivery in either variant.

One behaviour change to design for (per `hc --skill` and `hc send --help`; not simulated
here, since faking `blocked` needs an agent): `hc send` **refuses** when the target reports
`blocked` (exit 9) unless `--force`. That is better than ak's blind `pane send-text`, which
would type into a permission dialog. Under C, a blocked crew must escalate to the primary
instead of being rung again.

### The crux: can hc wake a primary that lives in a Rex block?

Three sub-questions, each answered against the live core.

**(a) Can hc address a terminal from outside a terminal?** **Yes — proven.** Every probe in
this evaluation ran from a plain shell that is not an hc terminal (`parent: null`, no
`HC_TERMINAL_ID`), and `hc send`, `hc get`, `hc read`, `hc label`, `hc kill`, `hc rm` and
`hc ls --label` all worked against terminals that shell did not attach to. That is the
capability shape C' actually needs: ak runs as a *program inside the primary's Rex block*, not
as an hc terminal, and it can still drive every crew.

The stronger claim — "a terminal owned by a *different holder/client*" — is implied but not
separately proven: hc's own manual says `hc ls` "includes your user's other live work",
`server.status` exposes a `holders` array, and `terminal.send`/`terminal.kill` are core RPC
methods rather than client-local ones. Verify it in stage 2 with two concurrent holders
before relying on it for multi-client setups.

**(b) Does `hc attach` from a Rex block make that block the legitimate viewer/parent?**
**Viewer, yes; parent, no.** Verified end to end: a Rex block running
`hc attach ak-rexmig-viewed` rendered the hc terminal's screen (`VIEWED-MARKER-from-hc`),
and typing into the Rex block (`rex send` + `rex send-key enter`) reached the hc program's
PTY. So a Rex block is a fully bidirectional hc client. But `parent` is a spawn-time fact
(`--parent` / `--no-parent`), there is no adopt/re-parent method among the 32 RPC methods,
and a client is not a terminal — so an attach block can never receive notes. `--observe`
adds a read-only mode (`--observe` never types or resizes), which is the right flag for a
passive crew viewer.

**(c) Does `hc send <primary>` work when the primary is pi-in-Rex and not in hc at all?**
**No.** The primary is not a terminal in the core, so it cannot be addressed: `hc send` on
an unknown name is `{"error":{"kind":"not_found"}}` with exit 3, and `hc` injects only
into PTYs it owns — it has no path into a Rex block's PTY.

**Therefore: hc cannot wake a Rex-native primary.** ak must keep owning the wake contract
— durable inbox plus a thin Rex injector — and hc is **runtime-only** (variant C'). The
only configuration where hc replaces the wake contract is C'', where the primary process
is itself an hc terminal and Rex merely displays it.

### Visibility

Under C the user watches a crew by opening a Rex block on `hc attach <crew>` (proven above),
or `hc attach --observe <crew>` for a strictly read-only view; `ctrl+\` detaches, and closing
the Rex block disconnects the viewer without touching the crew. ak can offer that as
`ak crew-view <slug>` (open a Rex block, return its id) in ~20 lines — the only genuinely
new code shape C needs.

`ak crew-status` gets *cheaper* than in Plan A: `hc ls --json` (or `hc ls --label crew=*`)
returns every crew's name, labels, `state`, `status`, `turn` and `exit_code` in one call,
with no per-crew subprocess and no `rex do -e` batching script. The pi panel's live column
becomes one `pi.exec("hc", ["ls", "--json"])`.

The ergonomics trade is real and worth naming: Plan A gives every crew a native Rex window
(click, zoom, resize, layout); C gives one attach block per viewed crew, and hc's own
answer to "arrange windows nicely" is `herdr-app`, which is the GUI the user is leaving.
C is better at *driving* crews and plainer at *watching* them.

### Cross-machine

`hc run --on <machine>`, `hc machine add|ls|login|update`, `hc connect` and `machine/t7`
addresses would let crews run on remote hosts with the same ak surface — and Rex has a
comparable `-S/--server` + `rex hosts`. **Defer it.** The transport is the easy half; a
remote crew needs a remote checkout, and ak's value is the isolated *worktree* (`jj
workspace` / `git worktree`) plus local review. Designing for it now would distort the
meta model for a capability nobody has asked for yet. The meta already has room
(`term_block=machine/t7`).

### Migration cost

| | Plan A (Rex seam) | Plan C' (hc runtime) |
| --- | --- | --- |
| rewrite the ~230 lines of `herdr_*` spawn/layout helpers | into Rex calls | into hc calls, shorter |
| agent identity | **invent** it (block label + persisted UUID) | native (`--name`, `--label`) |
| acceptance confirmation | port the poll + re-press ladder | **delete it** (`hc send --wait`, `hc wait`) |
| inject | two calls + newline hazard | one call |
| crew status for N crews | N block calls, or a Lua `rex do -e` script | one `hc ls --json` |
| new code required | none beyond the adapter | `ak crew-view` viewer shim (~20 lines) |
| wake the primary | Rex injector | Rex injector (same) |

C' is smaller by roughly the size of `crew_deliver_startup_prompt` (88 lines), the
acceptance half of `backend_wake` (~40 lines) and the panel's status batching (~30) — call
it ~130 lines net — and it removes a class of bugs (swallowed Enter, per-block status
marshalling) instead of porting them. The Rex work is not wasted: the primary still lives
in a Rex block, so `rex send`/`send-key`/`capture` stay load-bearing for the injector and
for `ak crew-view`.

### Is hc a stable seam to depend on?

Mostly yes, and more explicitly than Rex's own CLI:

- It publishes a machine contract: `hc schema` is an OpenRPC document with 32 methods,
  `hc connect` speaks the protocol over stdio, and `hc --help` documents stable exit codes
  (`3 not_found`, `7 needs_target`, `9 blocked`, `11 finished`). That is a seam *designed*
  to be driven by other software ("for app builders").
- It is versioned and self-updating (`hc 0.1.16`, `hc update [--version]`), with a clear
  compatibility signal (`hello` reports protocol generation and features).
- **Dropping herdr does not break hc.** hc is standalone: its own server, config dir and
  update path, and `herdr-app`'s manual is explicit that the app is only the window and
  that closing it does not kill terminals. hc is the successor runtime here, not a
  component of the GUI the user is leaving.
- The residual risk is vendor direction: `hc` and the abandoned GUI come from the same
  vendor, so if they stop shipping herdr-core, ak is on a runtime with no view product.
  Mitigation is cheap and already implied by the design: keep the `backend_*` seam (a third
  backend, `rex`, is a stage-1 deliverable regardless) so the runtime is swappable.
- Do not build on the undocumented parts: the internal `~/.config/herdr-core/templates/`
  format is fine to *read* (`hc templates` reported none installed) but ak must not install
  templates there, and `notes = false` is a user-owned global setting ak must not flip.

### Recommendation

**Adopt C', with Plan A retained as the view-layer mapping and the fallback.**

1. Runtime: hc. Crews become hc terminals (`--name crew-<slug>`, labels, `--keep`),
   spawned/injected/waited on read through hc.
2. Wake: ak keeps its durable inbox contract and wakes the primary through Rex — the
   primary is a Rex block and hc provably cannot reach it (crux (c)).
3. View: Rex. `ak crew-view` opens an `hc attach` block; `ak crew-status` uses `hc ls`.
4. Plan A stays in this document as the direct-Rex mapping, and it is what to fall back to
   if hc is rejected or later dropped.

This also means the *second* biggest deletion in the migration is not herdr-specific: the
startup/acceptance state machine in `crew_deliver_startup_prompt` (`bin/ak:1285-1372`) and
the confirmation half of `backend_wake` (`bin/ak:2263-2281`) exist to compensate for a
multiplexer that cannot model a turn. hc can, so they go.

## The wake seam is the migration

The primary is inside a Rex block; the crews it spawns are still Herdr panes. That
combination fails in two ways, and only one of them fails loudly.

**Reporting fails loudly.** `ak primary-set` resolves its target through
`herdr pane current` (`bin/ak:626`), which cannot work from a Rex block, so no
`.agent-kit/primary` file exists at all. `primary_notify` (`bin/ak:710`) then has no
target and skips the wake, and `backend_wake` (`bin/ak:2235`) is only ever entered
with a Herdr target. A crew's `ak done` still writes `report.md`, the inbox entry,
`chat.log`, and the lifecycle transition — the durable artifacts are written before
the wake is attempted — but the primary is told nothing and the command exits
non-zero with `undelivered_at` recorded in the crew `state` file.

**Spawning fails silently in the sense that matters.** `ak crew-spawn` only checks
that `herdr` is on `PATH` (`bin/ak:1378`), not that the caller is inside Herdr. From a
Rex block it therefore *succeeds*: it creates (or reuses) a Herdr `agent-kit`
workspace, opens a tab, and launches the crew there. The crew is real, its worktree is
real, and its report will be real — but it is invisible to the primary, who is looking
at Rex. This is the worst state in the current system: a green `crew spawned` over a
crew the primary cannot see.

Both are fixed by the same stage, which is why it comes first rather than last.

### Observed: the raw-pane fallback reported success into an editor buffer

This crew's own handback is the evidence. In this session `.agent-kit/primary`
contained a stale registration (`target=w31:p1`, `session=default`) written while the
primary was still a Herdr pane. `w31:p1` is not a shell and not an agent: it is an
`nvim` session editing
`…/mesh/infrastructure/staging/account-954976321309/eks-clusters/stg-gfin-mesh-eks-001/auth/data.tf`.
`backend_agent_status` correctly returned `agent_not_found`, at which point
`backend_wake` took its **raw pane input fallback**, sent the report text with
`pane send-text`, pressed Enter, and **returned 0**.

Consequences, in order of importance:

1. **False success.** `ak done` exited 0. No `undelivered_at` was recorded, no error was
   printed beyond a `note:`, and the report was considered delivered. It never reached
   the primary, who is in a Rex block.
2. **Unintended input into an unrelated program.** Herdr honours bracketed paste, so
   ~40 lines of report text were pasted into an nvim buffer in a staging infrastructure
   checkout. The on-disk file was not modified (the buffer was never written), so the
   recovery is a single `u` in that window; but a user who reflexively `:w` would commit
   crew prose into a terraform file.
3. **It contradicts the design note.** `docs/reporting-model.md` describes this path as
   the *safe* fallback for "a plain non-agent shell pane". A stale target is not
   necessarily a shell, and nothing verifies that the target is safe to type into.

This changes two things in the plan and is the reason for the first stage:

- `backend_wake` must never take the raw-input fallback on a *registered into another
  backend* target, and never without the caller opting in (`AK_WAKE_RAW_FALLBACK=1`).
  When the registration cannot be proven to be the right agent, the wake must fail
  loudly (return 1) and record `undelivered_at`, which is what the primary expected and
  what the durable report was designed for.
- Target registration must be validated against the *live backend* at wake time, not
  trusted from a file that can outlive the pane it names. Under Rex, `REX_BLOCK` plus an
  exit-3 check on `block inspect` gives that for free.

Stage 1's exit criteria below are written to catch exactly this case.

## Terminology

Rex's vocabulary is Herdr's with different words at each level, and one fewer level.

| Herdr | Rex | Notes |
| --- | --- | --- |
| session (`default`) | session (`mesh`, `craft`, `gateway`) | top level; label or `session:<uuid>` |
| workspace (`ak`, `agent-kit`) | — | no equivalent container; sessions are the top level |
| tab | window | `rex window ls\|new\|close`; a window is a tab in the CLI |
| pane | block | `rex block ls\|inspect\|close` |
| pane id `w0:p4`, tab id `w31:t5` | `block:<uuidv7>`, `window:<uuidv7>` | short form = the last 6 hex chars |
| `herdr agent get … agent_status` | `rex block call -b ID program_status` → `records[].state` | OSC 7501, emitted by the program |
| `herdr notification show` | — | gap, see [Gaps](#gaps) |
| `herdr server --session X` | one server | autostarts; `rex whoami` reports it |

The missing workspace level simplifies rather than complicates: `herdr_resolve_workspace`
(`bin/ak:377`) exists to pick a workspace and degrade when the label is missing, and
that whole decision collapses into "which session".

## Identity and environment

A Rex block tells the program running in it exactly where it is. Verified with a
throwaway session (`rex new ak-rexmig-probe`, since killed):

```sh
$ rex run -s ak-rexmig-probe --label envprobe --keep-open --json -- sh -c 'env | grep -i "^REX_"'
REX_BLOCK=block:01a1afc0-e6c8-713c-86d6-6d1961ecdf14
REX_SESSION=session:01a1afc0-97ed-70fa-b8e7-6e5f61caf653
REX_SERVER=unix:///Users/dat.nguyen/Library/Application%20Support/rex/server.sock
REX_BIN_DIR=/Users/dat.nguyen/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS
```

This is the single biggest structural improvement over Herdr. `REX_SESSION` and
`REX_BLOCK` are full UUIDs, exported by the terminal itself, so:

- `ak primary-set` can self-register with **zero arguments** and no human-typed id.
- The crew's own target is known at spawn time without asking the multiplexer.
- The values are set by the same process that created the terminal, so there is no
  "pane current" round trip that can disagree with reality.

Two operational caveats, both verified:

- `rex` is not on `PATH` on this machine. It lives inside the app bundle
  (`/Applications/Rex Beta.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex`), and
  `$REX_BIN_DIR/rex` resolves inside a Rex block. The adapter must try `$REX_BIN_DIR/rex`
  before `command -v rex`, exactly as `~/.scripts/rex-agents` already does.
- Version flags differ: `rex --version` is an error; the command is `rex version`.
  The CLI on disk (`0.0.1793645657-gd018d2`, api revision 10) is newer than the running
  server (`0.0.1793131181-gdd9a20`, api revision 0). The adapter must feature-probe
  rather than assume CLI and server agree, and `ak doctor` should print both.

## Target stability

The historical Herdr failure — a registered `w0:p4` vanishing when a workspace was
regenerated as `w1B`, so `ak done` failed loudly on a target that no longer existed —
is fixed structurally, not cosmetically.

Rex resource ids are UUIDv7 values assigned at creation. Layout operations (`move`,
`swap`, `zoom`, `focus`) change placement only; the window and block ids in
`session.view` are unchanged. Nothing regenerates a container, so there is no
equivalent of "the workspace was recreated, so your pane id is now wrong".

Two honest qualifications:

- **A block dies with its program.** Rex closes a terminal when its child exits unless
  the block was created with `--keep-open`. A dead crew therefore resolves to
  `Error: block target "…" not found` with **exit code 3** — a *detectable* failure, not
  a stale target pointing at someone else's terminal. That is the property Herdr
  lacked. Recommendation: spawn crews with `--keep-open` so the block survives a crash
  for post-mortem, and treat `process.last_exit` as "gone".
- **Async deletion is still possible.** Another client can close a window while ak
  holds the id. `exit 3` on every Rex call is the contract to check; it must map to
  ak's existing `agent_not_found` sentinel.

## Capability mapping

Every Herdr operation ak performs, its Rex equivalent, and how confident the mapping is.

| # | Herdr operation (ak call site) | Rex equivalent | Confidence |
| --- | --- | --- | --- |
| 1 | `pane current` — `primary_set` (`bin/ak:626`) | `$REX_SESSION` + `$REX_BLOCK`; fallback `rex block inspect $REX_BLOCK` | high, verified |
| 2 | `pane get` / `agent get` target validation (`bin/ak:637`) | `rex block inspect TARGET --json`; `exit 3` + `target not found` | high, verified |
| 3 | `workspace list\|get\|create` (`bin/ak:345-395`) | `rex ls --json`, `rex new LABEL --json`, `rex session inspect --json` | high, shape differs |
| 4 | `tab create` (`bin/ak:473`) | `rex window new -s S LABEL -c CWD --json -- CMD` → `{window_id, block_ids}` | high, verified |
| 5 | `pane run` command launch (`bin/ak:527`) | same call — the command goes after `--` | high, verified |
| 6 | `agent start --kind K --name N` (`bin/ak:440`) | none; identity is `--label crew-<slug>` on the window and block | **gap** (identity only) |
| 7 | `agent get` / `agent list` status (`bin/ak:2342`) | `rex block call -b ID program_status`; batch all via one `rex do -e` | high, verified |
| 8 | `agent wait --until working` (`bin/ak:2275`) | `rex.wait("program_status_changed", …, T)` in `rex do`, or poll `program_status` | medium, primitive verified |
| 9 | `agent send` / `agent prompt` (`bin/ak:2253`) | `rex send -b ID TEXT` then `rex send-key -b ID enter` | high, verified |
| 10 | `pane send-text` (`bin/ak:2283`) | `rex send` (literal text; also reads stdin) | high, verified |
| 11 | `pane send-keys enter` (`bin/ak:2287`) | `rex send-key enter` | high, verified |
| 12 | `pane read --source recent --lines N` (`bin/ak:2304`) | `rex capture -b ID --trim` + `tail -n N`, or `block call format {"max_bytes":N,"trim":true}` | high, verified |
| 13 | `notification show --sound done` (`bin/ak:2229`) | none | **gap**, see below |
| 14 | `tab close` (`bin/ak:2365`) | `rex window close -s S ID` (or `rex block close`) | high |
| 15 | `status --json --session`, `server --session` (`bin/ak:329-341`) | one server, `--autostart` default; `rex whoami --json` | n/a — delete |
| 16 | generation probes (`agent start --help`, `agent --help`, `agent wait --help`) (`bin/ak:417-439`) | not needed; `rex version` / `rex api list` describe the live server | n/a — delete |
| 17 | `pane read` for marker text — `backend_pane_contains` (`bin/ak:2334`) | `rex capture` + `grep -F`, unchanged shape | high |

The state vocabulary maps one-for-one, which is what lets the existing spawn-time
acceptance logic survive verbatim:

| Herdr `agent_status` | Rex `program_status.records[].state` |
| --- | --- |
| `idle` | `idle` |
| `working` | `working` |
| `blocked` | `blocked` |
| `done` | `done` |
| — | `error` |
| `pending` | none (use "block exists, no records yet") |
| `agent_not_found` | `exit 3`, `Error: block target … not found` |
| `unknown` | call failed, or `records: []` |

Note that `rex wait` is **not** the equivalent of `herdr agent wait`: `rex wait` returns
when a block's *child process exits*, which is a liveness wait. Acceptance of an
injected prompt needs an agent-state wait, which comes from `program_status`.

## Wake primitive translation

ak's wake path is four primitives. Each has a direct Rex translation. **This whole section
survives shape C'**: the primary is a Rex block under every variant, so this is the *primary
wake* mapping, not a crew-runtime one. What changes under C' is only the crew side
(`backend_*` becomes hc); registration, addressing and the injector are unchanged.

### Registration

Today `primary_set` asks Herdr for the current pane and stores its pane id. In Rex it
reads the environment — no subprocess, no ambiguity — and validates that the block
still exists:

```sh
target=${REX_BLOCK:-}
session=${REX_SESSION:-}
[ -n "$target" ] && [ -n "$session" ] || {
    printf 'not inside a Rex block; pass an explicit target or run from Rex\n' >&2
    exit 1
}
rex block inspect "$target" --json >/dev/null 2>&1 || {
    printf 'primary target not found: %s\n' "$target" >&2
    exit 1
}
```

`.agent-kit/primary` gains `backend=rex` and keeps `schema=ak-primary.v1`; `session`
holds a full `session:<uuid>` instead of `default`, and `target` holds a full
`block:<uuid>`. `agent`, `tab`, and `workspace` become `label`, `window`, and
`session:<uuid>` respectively (or are dropped — nothing reads them; only `target`,
`session`, `inject`, `session_id`, `pi_session`, and `registered_at` are load-bearing).
An older ak reading this file would try to use a `block:` id as a Herdr pane and fail
loudly, which is the desired direction of failure.

### Injection

`rex send` writes literal text and does **not** submit; `rex send-key enter` submits.
That split is the same contract as `pane send-text` + `pane send-keys enter`, so
`backend_wake`'s two-failure-modes structure (return 1 = send failed, return 2 =
submitted but not confirmed) carries over unchanged.

One new hazard: a newline inside the payload is an implicit submit. ak's wake text is
already flattened to one line and prefixed `[crew <slug>]`, so this is safe as long as
that invariant is enforced rather than assumed. `rex send` also reads stdin
(`printf '%s' "$msg" | rex send -b ID`), which avoids argv limits for long reports.

### Acceptance confirmation

This is the one primitive worth designing carefully, because Herdr's
`agent wait --until working` was the fix for "the Enter was swallowed by the TUI".

Rex offers three candidate mechanisms; ship the middle one.

1. `rex events -s SESSION --json` and watch for `program_status_changed`. Correct, but
   it streams until interrupted (`--timeout` bounds only connection setup), so a single
   shot needs an external `timeout`, and it holds a connection open per wake.
2. **Poll `program_status` on a deadline.** This is exactly what Herdr's
   `agent wait --until` did internally, costs one block method call per poll, and has no
   lifecycle to leak. Recommended default.
3. `rex do -e` with `rex.wait("program_status_changed", {block_id=…}, T)`, which is a
   real event wait with a real timeout — verified to return within T with `nil` when no
   event arrives. Cleaner, but relies on the Lua filter semantics, which are not yet
   proven against a live agent. Keep as a follow-up optimization.

Sketch of the recommended poll, reusing the existing state machine:

```sh
# md_rex_status: prints idle|working|done|blocked|error|agent_not_found|unknown
md_rex_status() {
    session=$1 block=$2
    out=$(rex block call -s "$session" -b "$block" program_status 2>&1) || {
        case "$out" in
        *"not found"*) printf 'agent_not_found\n' ;;
        *) printf 'unknown\n' ;;
        esac
        return 0
    }
    status=$(printf '%s' "$out" | jq -r '(.records // [])[0].state // empty' 2>/dev/null)
    printf '%s\n' "${status:-unknown}"
}
```

The acceptance rule then stays word for word what
`crew_deliver_startup_prompt` already implements (`bin/ak:1285-1372`): ready means
`idle` or `done`; accepted means leaving that state into `working`/`blocked`, or
`idle → done`; re-press Enter (never retype) while the agent sits idle with the text in
its composer; a vanished target is a hard failure.

**The fallback, and its risk.** If a harness never emits OSC 7501, `records` is empty
and status is `unknown`. Then the only available proof is the prompt text becoming
visible in a capture — the marker path ak already has for arbitrary `AK_CREW_COMMAND`s.
Do **not** fall back to "the send and the Enter exited 0, therefore it was delivered":
that is precisely the false-delivered report the current design exists to prevent, and
it would re-open the original bug. The risk of the capture fallback is a *false
negative* (text rendered but the agent wedged), which fails closed and prompts a
retry; the risk of exit-code-as-delivery is a *false positive*, which fails open.

### Addressing

Persist the **full** id (`block:<uuid>`), and accept short ids, labels, and suffixes on
input. Reasons:

- The short 6-hex form is derived from the same UUID (the last six hex characters), so
  it is stable, but it can match more than one resource; `target.resolve` explicitly
  reports "several" matches, and the CLI docs advise full ids in later commands.
- A block label (`crew-<slug>`) is human-meaningful but not unique across sessions and
  can be renamed by `rex block rename`. Use it for display, never for addressing.
- Full ids are what `REX_BLOCK` already gives ak for free.

## Command-by-command inventory

`bin/ak` contains 168 lines with a Herdr reference (200 occurrences) across 2,831 lines.
Grouped by purpose, with the line range of each function and its Herdr reference count.

### Spawn and layout — `bin/ak:329-558`

| Function | Lines | Refs | Herdr calls | Rex replacement |
| --- | --- | --- | --- | --- |
| `herdr_server_ensure` | 329-344 | 5 | `status --json --session`, background `server --session` | delete; Rex autostarts |
| `herdr_workspace_id` | 345-376 | 7 | `workspace list\|create` | `rex ls --json` / `rex new` |
| `herdr_resolve_workspace` | 377-395 | 9 | `workspace get`, `$HERDR_WORKSPACE_ID` | pick session from `REX_SESSION` / `AK_REX_SESSION` |
| `herdr_agent_kind_of` | 396-403 | 2 | static kind list | delete (no agent kind) |
| `herdr_valid_agent_name` | 404-416 | 5 | name validation | delete; use block label |
| `herdr_agent_pane_attach_supported` | 417-426 | 5 | `agent start --help` probe | delete (no such surface) |
| `herdr_agent_prompt_supported` | 427-432 | 3 | `agent --help` probe | delete |
| `herdr_agent_wait_until_supported` | 433-439 | 3 | `agent wait --help` probe | delete |
| `herdr_agent_start_retry` | 440-472 | 7 | `agent start --kind/--pane` | delete; `window new -- CMD` starts the process |
| `herdr_tab_create` | 473-540 | 16 | `tab create`, `pane run`, `agent start` | `rex window new -s S LABEL -c CWD --json -- CMD` |
| `herdr_tab` | 541-558 | 3 | user-facing `ak herdr-tab` | `ak rex-window` (same body, new call) |

Ten functions collapse into one Rex call. `herdr_tab_create`'s 16 references are almost
entirely branching for Herdr generations ak then works around (`pane run` because 0.7
cannot attach an agent to an existing pane); Rex has nothing to work around.

### Primary registration and wake — `bin/ak:598-723`

| Function | Lines | Refs | Herdr calls | Rex replacement |
| --- | --- | --- | --- | --- |
| `is_registered_crew_target` | 598-612 | 2 | reads `herdr_pane`/`herdr_tab` from metas | read `term_block`/`term_window` |
| `primary_set` | 613-691 | 2 | `pane current`, `pane get` | `$REX_BLOCK` + `block inspect` |
| `primary_target` / `primary_session` / `primary_inject` | 692-709 | 0 | — | unchanged |
| `primary_notify` | 710-723 | 1 | (comment; calls `backend_notify` + `backend_wake`) | unchanged; backends supply the behaviour |

`is_registered_crew_target` is the guard that stops a crew from registering itself as
the primary. Preserving it is required, and it becomes *easier*: compare the candidate
against `term_block`/`term_window` from crew metas instead of parsing Herdr field names.

### Startup delivery — `bin/ak:1285-1372`

`crew_deliver_startup_prompt` (1 reference, in its doc comment) is already
backend-neutral: it calls `backend_agent_status`, `backend_pane_send`,
`backend_pane_submit`, and `backend_pane_contains`. Only the comment needs rewriting.
This function is the best evidence that the existing seam was the right shape.

### Spawn body — `bin/ak:1373-1528`

`crew_spawn` (8 references) mixes three concerns: `need herdr` gating, layout via
`herdr_tab_create`, and the `HERDR_CREATED_*` environment contract used to fill the
meta (`bin/ak:1497-1507`):

```
herdr_session / herdr_workspace / herdr_tab / herdr_pane
```

The Rex path writes `backend=rex` plus generic `term_session`, `term_window`,
`term_block`, and a `label`. `HERDR_CREATED_*` should become `TERM_CREATED_*` emitted by
the backend function, so `crew_spawn` never names a multiplexer.

### Supervision reads — `bin/ak:1538-1635`, `1720-1741`, `2019-2102`

| Function | Lines | Refs | Notes |
| --- | --- | --- | --- |
| `crew_status` | 1538-1576 | 2 | reads `herdr_pane`/`herdr_session` from meta |
| `crew_audit` | 1577-1635 | 2 | same |
| `crew_cost_prompt` | 1720-1741 | 2 | delivers a prompt to each live crew |
| `crew_peek` | 2019-2030 | 2 | `backend_pane_read` with `--lines` |
| `crew_send` | 2031-2102 | 0 | calls `inbox_ring` |
| `crew_sweep` | 2103-2129 | 0 | ring ladder |

`crew_peek`'s `lines` argument has no Rex equivalent; capture the block and `tail -n`.
`inbox_ring` (`bin/ak:947-975`, 2 refs) and `pending_sweep` (`bin/ak:1156-1193`, 2 refs)
read the meta fields directly and call `backend_agent_status` / `backend_pane_send`;
they need the same field accessor change and nothing else.

### Cleanup — `bin/ak:1830-2014`

`crew_finish` (3 references) closes the crew tab through `backend_tab_close`
(`bin/ak:1945-1955`) and tolerates its absence. In Rex this becomes
`rex window close`; because a window owns its blocks, closing the window is the exact
analogue of closing a Herdr tab. The `--abandon` path keeps its current semantics.

### Backend seam — `bin/ak:2205-2371`

`backend_kind`, `backend_require` (hard-rejects anything but `herdr`), `backend_notify`,
`backend_wake` (12 refs, the densest Herdr block in the file), `backend_pane_read`,
`backend_pane_send`, `backend_pane_submit`, `backend_pane_contains`,
`backend_agent_status`, `backend_tab_close`.

### Everything else

- `doctor` (`bin/ak:199-215`, 3 refs): `herdr status --json` → `rex whoami --json`, plus
  `rex version`.
- `usage` (`bin/ak:4-82`, 2 refs): the `AK_BACKEND` line and `ak herdr-tab` entry.
- Dispatcher (`bin/ak:2725-2728`): the `herdr-tab)` case.
- Comments only: `bin/ak:1270-1280` (spawn comment block), `bin/ak:2203`.

### Outside `bin/ak`

| File | Coupling |
| --- | --- |
| `extensions/pi/crew-status.ts` | 23 lines, 29 occurrences. `herdr agent list --session` for live status (`:414`), crew/pane identity via agent name (`:681-690`), `herdr_session`/`herdr_pane` meta fields (`:358-360`), per-call subprocess timeout (`:523`), status vocabulary (`:389-414`) |
| `tests/*.sh` | 42 occurrences across 5 scripts — see [Test impact](#test-impact) |
| docs, `README.md`, `shared.md`, skill | 166 occurrences across 19 files — see [Docs impact](#docs-impact) |

The extension is the one place besides `backend_wake` where the migration is more than a
rename, because it batches status for many crews: `herdr agent list` returns every agent
in one subprocess, while `program_status` is a per-block method. A single `rex do -e`
script that walks `session.view` and calls `block.method` per block returns the whole
table over one connection — verified against a live session (12 blocks, correct
`done`/`none` split) — so the panel keeps its one-subprocess cost with a small refactor
rather than N round trips.

## Gaps

| Gap | Why it matters | Proposed workaround | Risk |
| --- | --- | --- | --- |
| No `notification show` | `ak done` / `crew-report` show a desktop notification | `osascript -e 'display notification …'` behind `backend_notify`; or write OSC 9 from the harness | shows as "Script Editor"; no sound control; macOS-only |
| No named agent *(Plan A only — hc closes this)* | identity for "this block is crew X" | `--label crew-<slug>` on the window and block, plus the persisted block id as the authority | a label can be renamed; never address by label |
| No `pending` state | spawn-time UI says "starting" | block exists + `records: []` + meta `created_at` grace window | a slow-starting agent looks unknown for a few seconds |
| `pane read --lines N` | `crew-peek <slug> [lines]` | `rex capture --trim` + `tail` | whole scrollback is read first (up to ~64 MiB) |
| No per-session server | `herdr_server_ensure` | delete; `--autostart` (default true) plus `rex whoami` reachability | none |
| `rex resize`, `rex block new` unimplemented | — | ak uses neither | note it so future work does not design on them |
| Newline in `rex send` submits | injection must be one line | keep the existing flatten-then-`send-key enter` contract; assert it | a multi-line payload would submit early |
| CLI/server version skew | `api: revision 0` server vs revision 10 CLI | feature-probe; print both in `ak doctor`; resolve `$REX_BIN_DIR/rex` first | a newer CLI may advertise flags the server rejects |

## Primary inside Rex vs primary inside Herdr

Today, with no migration applied. "Fails loudly" means non-zero exit with a message;
"silently wrong" means the command reports success but the primary's view is incorrect.
This matrix is **shape A's** crew column: under the recommended C' the crew-side rows
resolve through hc instead (see the fit table above), while the primary-side rows —
`primary-set`, notification, wake, `doctor`, the panel — behave the same either way,
because those are all wake/view concerns rather than runtime ones.

| Command | Primary in Rex | Primary in Herdr |
| --- | --- | --- |
| `ak role`, `ak whoami`, `ak phase`, `ak chat` | works | works |
| `ak primary-show` | works (`no primary registered`) | works |
| `ak primary-set` | **fails loudly** (`could not inspect current Herdr pane`) | works |
| `ak crew-spawn` | **silently wrong** — succeeds into a Herdr workspace the primary cannot see, so the crew is real but invisible and its handback can never arrive | works |
| `ak crew-report`, `ak done`, `ak reply` | report + inbox + chat durable, but the exit status does not tell you whether the primary saw it: **no registration** → wake skipped silently, exit 0; **stale Herdr registration** → raw-pane fallback types the report into whatever occupies that pane and exits 0 (observed, see above); only an in-agent-but-unconfirmed target gives the documented non-zero + `undelivered_at` | works |
| notification on report (`backend_notify`) | **silently no-op** — no target, so notify and wake are both skipped | works |
| `ak crew-status`, `ak crew-audit` | correct for the Herdr crews it can see, which is precisely the trap: the primary's Rex session shows none of them | works |
| `ak crew-peek` | works on the crew's Herdr pane (never on the primary's Rex block) | works |
| `ak crew-send` (ring) | works — rings the crew's Herdr pane; the primary just cannot see the crew | works |
| `ak crew-finish` | closes the Herdr tab; VCS cleanup is correct either way | works |
| `ak doctor` | **false green** — reports `ok: herdr`, says nothing about Rex | reports herdr only |
| pi `crew-status` panel | renders nothing (no `pi_session` token to own) | works |

The asymmetry is what makes this hard to diagnose: every crew-side command keeps working,
because `crew-spawn` still targets Herdr and writes `herdr_*` meta. Only the
primary-facing half is broken, and it is broken at the exact point that is supposed to
close the loop.

After stage 1 the Rex column becomes: `primary-set` self-registers; `crew-report` /
`done` / `reply` wake and exit 0; notifications use the `osascript` fallback; `ak doctor`
reports the Rex server. `crew-spawn` still targets Herdr until stage 2, so `crew-peek`,
`crew-send`, `crew-status`, and the panel stay Herdr-shaped until then — which is why
stage 2 must follow immediately rather than wait for docs or tests.

## Does `rex skill setup` replace ak's wiring?

It layers underneath; it does not replace anything. The same holds for hc's equivalent:
`hc --skill` is a manual, not an installer, and it describes a *runtime*, so ak consumes it
as a contract (spawn flags, exit codes, status vocabulary) rather than as a source of
delivery semantics. Neither vendor's agent-integration layer provides durable, acknowledged
message delivery, which is the part of ak that must survive both.

What it installs: a skill that teaches an agent to use the `rex` CLI, plus per-session
hooks (where supported) that tell the agent which Rex session and terminal it is in.
On this machine: Claude Code and Codex hooks are installed; Pi and OpenCode report
`hook unsupported`. The pi process inside Rex nevertheless reports
`{"state":"done","app":"pi"}`, so the status signal arrives independently of Rex's hook
installer.

Why layering is the right answer:

- ak's wake path is a **durable delivery contract** — `report.md`, the inbox record, the
  ring ladder, `undelivered_at`, the lifecycle state machine. Rex's hooks carry a
  *location* into an agent at startup; they deliver no messages and have no
  acknowledgement, retry, or audit trail.
- ak should adopt the two things Rex genuinely standardises: the `REX_SESSION`/
  `REX_BLOCK` environment contract for self-identification (it replaces
  `herdr pane current`), and OSC 7501 `program_status` as the liveness signal.
- ak must **not** depend on `rex skill setup` having been run: it mutates
  `~/.claude/settings.json` and `~/.codex/hooks.json`, Pi has no hook support, and a
  user-level installer is not something `ak` may assume. Document it as recommended for
  agent harnesses, and keep the capture-marker fallback for harnesses that emit nothing.

## Recommended abstraction

**Keep `backend_*`. Do not introduce a parallel `term_*` family.**

The seam ak needs already exists and is already documented in `docs/roles-model.md`:
ten `backend_*` functions selected by `AK_BACKEND`, with
`backend_wake`/`backend_notify`/`backend_pane_*`/`backend_agent_status`/
`backend_tab_close` covering every presentation-time operation. Renaming it to `term_*`
would churn `bin/ak`, the docs, and the tests for no behavioural gain, and would leave
two names for one concept.

The real defect is not the name — it is **coverage**. Spawn and layout bypass the seam
entirely and call `herdr_*` helpers directly, which is why the codebase has both a clean
backend seam and roughly 230 lines of Herdr-specific layout code (`bin/ak:329-558`). The
migration should complete the seam, not rename it:

```sh
backend_kind                    # existing — now one of hc | rex | herdr
backend_require                 # existing — keep failing loudly on unknown values
backend_self_target             # NEW: "<runtime-target>" from HC_TERMINAL_ID/REX_BLOCK/HERDR_PANE_ID
backend_target_exists           # NEW: exists/live check; maps not_found (exit 3) to a sentinel
backend_spawn_block             # NEW: slug, cwd, argv -> the runtime's address
backend_agent_status            # existing — hc: `hc get .status`; rex: program_status
backend_wake                    # existing — CREW-side wake/steer only under shape C'
backend_pane_read|send|submit  # existing — hc: read / send (submit folded in)
backend_notify                  # existing — osascript fallback
backend_tab_close               # existing — hc: kill+rm; rex: window close
```

### The role split shape C' forces

Plan A conflated two different questions in one function. `primary_notify`
(`bin/ak:710`) calls `backend_wake` with `$(backend_kind)` — the *crew* backend — even
though its target is the *primary*. That only works while everything runs on one
multiplexer. Under C' crews are hc and the primary is a Rex block, so the two roles differ
by construction and must be separated:

- **`backend_*` = the crew runtime.** Selected per crew from `meta` (`backend=hc|herdr`).
  Spawn, inject, status, read, close. Never used to wake the primary.
- **`primary_*` = where the supervisor lives.** Selected from `.agent-kit/primary`
  (`backend=rex|hc|herdr`), independent of the crew runtime. `primary_notify` dispatches
  on *that* value: `rex` -> `rex send -b` + `rex send-key -b enter`; `hc` -> `hc send`;
  `herdr` -> today's path.

This is the smallest change that makes mixed setups correct — hc crews reporting to a Rex
primary, an old herdr crew reporting to the same primary, and (later) a primary that has
moved to hc — without a fourth abstraction.

Rules that keep the seam honest:

- Herdr generation probing stays **inside** the herdr implementation. No
  `herdr_agent_*_supported` call may survive above the seam.
- No caller may name a multiplexer. `crew_spawn`, `crew_finish`, `crew_peek`,
  `inbox_ring`, and `pending_sweep` all go through `backend_*`, and `TERM_CREATED_*`
  replaces `HERDR_CREATED_*`.
- `backend_kind` resolution: explicit `AK_BACKEND`, else `$HC_TERMINAL_ID` → `hc`,
  else `$REX_BLOCK` set → `rex`, else `$HERDR_PANE_ID` → `herdr`, else today's default
  (until stage 6).
- **Per-crew backend, not per-machine.** During the migration a machine can hold hc, rex,
  and herdr crews. Meta records `backend=hc|rex|herdr`; crew-scoped operations select it
  from meta (`AK_BACKEND=$(crew_field slug backend) backend_wake …`), so finishing or
  peeking an old Herdr crew still works after the default flips to hc. This is the single
  most important rollback property and it costs one env prefix per call site.
- **The primary is not a crew.** Its backend comes from `.agent-kit/primary`, never from
  the crew runtime or `AK_BACKEND`. Getting this wrong is what produces today's
  "happily woke a Herdr pane that no longer exists" behaviour.
- Meta field migration: write `backend=` plus generic `term_session`, `term_window`,
  `term_block`; read them through one accessor that falls back to `herdr_session`,
  `herdr_tab`, `herdr_pane` when `backend` is absent. Generic *fields* are justified
  (they are a data contract read by an extension and by in-flight crews); generic
  *function names* are not. Under C' `term_block` holds the hc address or `machine/t7`,
  and `term_window`/`term_session` are often empty — the accessor must tolerate that.

Two rejected alternatives worth recording: a `term_*` rename (no behavioural gain, two
names for one seam), and a direct client for Rex's Unix-socket control API (remove the
subprocess cost, but track `api: revision N` forever). Neither is worth it. If hc's RPC is
wanted later, `hc connect` already speaks it over stdio, so the subprocess can be replaced
without changing the seam's shape.

## Staged migration

Each stage is independently releasable and independently revertible. **Stages 1–3 are the
functional migration; 4–6 are cleanup.** This plan is written for shape C' (hc runtime, Rex
view). If the runtime decision goes the other way (shape A), swap stage 2 for the Rex
adapter in [Recommended abstraction](#recommended-abstraction) — stages 1 and 4–6 are
unchanged, because wake and cleanup are runtime-independent.

### Stage 0 — inventory and decision (this document)

Deliverable: `docs/rex-migration.md`. No code change.

Exit criteria: the runtime choice (decision 0) is made, the capability table and gap list
are reviewed, and decisions 1–9 below are answered or explicitly deferred.

### Stage 1 — wake the primary (the blocking stage)

Runtime-independent, and it ships first under either shape: the primary already sits in a
Rex block, so this is what makes every other stage testable.

Scope: `backend_kind`, `backend_require`, `primary_set`, `primary_notify`,
`backend_notify`, `backend_agent_status` (rex branch, used to probe the target),
`ak doctor`, and the raw-pane fallback gating.

Deliverables:

- `AK_BACKEND` accepts `hc`/`rex`; `herdr` still works, unchanged.
- `ak primary-set` self-registers from a Rex block with no arguments (env-based), validates
  the block with `rex block inspect`, and records `backend=rex`.
- `primary_notify` dispatches on the **primary's** backend (`.agent-kit/primary`), not the
  crew backend, and injects via `rex send -b` + `rex send-key -b enter`.
- The raw-pane fallback is refused unless explicitly enabled (decision 8), so a stale
  registration fails loudly instead of typing into an editor.
- `ak doctor` reports the Rex server, account and version, plus `hc server status` and
  `hc --version`, and stops reporting a false green.

Exit criteria: a crew report wakes the Rex primary and the wake is *confirmed*; a dead or
stale target produces `undelivered_at`, a non-zero exit, and **no keystrokes** anywhere
(the `w31:p1` nvim incident below must be unreproducible); `AK_BACKEND=herdr` still passes
the existing wake test.

### Stage 2 — the hc runtime adapter

Scope: `backend_spawn_block`, `backend_agent_status`, `backend_wake` (crew side),
`backend_pane_read|send|submit`, `backend_tab_close`, `crew_spawn`,
`crew_deliver_startup_prompt` (mostly deletion), `crew_finish`, `crew_peek`,
`crew_status`, `crew_audit`, `crew_cost_prompt`, `inbox_ring`, `pending_sweep`,
`is_registered_crew_target`, plus `term_*` meta fields and the `backend=` marker.

Deliverables:

- `ak crew-spawn` runs `hc run --bg --name crew-<slug> --label crew=<slug> --cwd <worktree>
  --keep --no-notify -- <harness>`, records `backend=hc` and the hc address, and proves
  startup delivery with `hc wait` + `hc send --wait` instead of the hand-rolled ladder.
- `ak crew-finish` does `hc kill` + `hc rm`; `ak crew-peek` does `hc read --lines N`.
- `ak crew-status` / `ak crew-audit` read one `hc ls --json` for every crew.
- A blocked crew escalates instead of being re-rung (`hc send` refuses blocked, exit 9).
- The nine `herdr_agent_*`/`herdr_workspace_*` helpers and their probes are deleted; the
  acceptance state machine in `crew_deliver_startup_prompt` collapses to `hc send --wait`.

Exit criteria: a full spawn → steer → ack → report → finish cycle with all crews in hc and
zero herdr involvement; `hc ls` empty after the cycle; an old Herdr crew can still be
peeked and finished; the raw-fallback and newline hazards are gone by construction.

### Stage 3 — supervision surfaces and the Rex viewer

Scope: `extensions/pi/crew-status.ts`, `ak crew-view` (new, ~20 lines), `ak chat`,
`ak crew-send` ring transport, docs-adjacent help text.

Deliverables:

- The pi panel's live column is one `pi.exec("hc", ["ls", "--json"])`, filtered by
  `crew=` labels, with status words from `.status`/`.state`.
- `ak crew-view <slug>` opens a Rex block running `hc attach <address>` (`--observe` when
  asked for read-only) and prints the block id; closing it does not touch the crew.
- `ak crew-send` rings through one `hc send`.

Exit criteria: the user can watch and take over a crew from Rex while ak drives it, and the
panel shows hc status without any per-crew subprocess.

### Stage 4 — docs

Rewrite the operational docs (see [Docs impact](#docs-impact)) against the shipped
behaviour. `docs/herdr-workflow.md` becomes `docs/runtime-workflow.md` (the runtime is now
hc, not herdr), with the Herdr appendix and the Rex viewer notes retained so
`ak docs show herdr-workflow` keeps resolving during the compat window.

### Stage 5 — tests

Convert the five affected scripts (see [Test impact](#test-impact)) and add an hc-specific
live test. Isolation improves here: `HC_SESSION=<scratch>` gives a **private core** with
its own server process (verified: separate pid, empty terminal list, `hc server stop`
afterwards), so the live tests stop borrowing the user's real multiplexer.

### Stage 6 — retire Herdr (and choose what Rex is)

Remove `herdr_*` helpers, the `herdr` branch of every `backend_*`, the `herdr_*` meta
fallbacks, `AK_HERDR_*`, the Herdr appendix, and — if shape C' holds — the Rex-native crew
window path as well, leaving Rex as a pure view plus wake injector.

Gate: no live Herdr crews, no worktree still carrying `herdr_*` meta, and the user has
confirmed Herdr is retired. Note that "delete Herdr" is now two decisions, not one: retire
the runtime (hc replaces it) and decide whether Rex keeps native crew windows (Plan A
behaviour) or only viewers.

## Test impact

Five scripts reference Herdr (42 occurrences); two of them only in comments.

| Script | Refs | What is Herdr-coupled | Work |
| --- | --- | --- | --- |
| `tests/test-p0-wake-acceptance.sh` | 20 | Create a throwaway herdr workspace+tab, read `herdr_pane`/`herdr_tab` from meta, assert `herdr agent get` status, and probe `agent wait --status` vs `--until` | Parameterize by `TEST_BACKEND`; keep the assertions identical (text delivered, Enter sent, acceptance confirmed, timeout reported as unconfirmed). The generation probe disappears; the Rex branch needs a probe that emits OSC 7501 or the capture-marker fallback. Highest-value test in the suite — convert first |
| `tests/test-p0-delivery.sh` | 14 | Same fixture pattern; asserts pane/session/tab fields exist in meta and reads live status via `herdr agent get` | Fixture becomes `rex new <probe> --json` + `rex window new`; status read via `rex block call program_status`; teardown `rex kill <probe>`. Assert `term_session`/`term_window`/`term_block` instead of `herdr_*` |
| `tests/test-ladder-correlation.sh` | 3 | Hand-writes a meta with `herdr_session=default`, `herdr_pane=$pane` to simulate a dead target | Add `backend=herdr|rex` to the fixture; the "dead target" path must produce the same `agent_not_found`/escalate behaviour from Rex's `exit 3` |
| `tests/test-inbox-protocol.sh` | 2 | Comments only ("no herdr, no live agent"); fixture has no pane | Comment update; the fixture must gain `backend=` if any reader starts requiring it |
| `tests/test-protocol-adversarial.sh` | 2 | Comment only ("nothing touches real crews or herdr") | Comment update |

New: `tests/test-hc-crew-cycle.sh` (with `HC_SESSION=<scratch>` for a private core, so it
cannot disturb the user's terminals) covering spawn → `hc send` → `hc wait` → read → kill/rm,
and `tests/test-rex-wake.sh` mirroring the wake-acceptance assertions against Rex, and
ideally one Rex test for the `exit 3` → `agent_not_found` mapping, because that mapping
is what preserves the historical "vanished target fails loudly" guarantee.

## Docs impact

166 occurrences across 19 files. Grouped by how much of the prose actually changes.

| Doc | Refs | Change |
| --- | --- | --- |
| `docs/herdr-workflow.md` | 10 | becomes `docs/runtime-workflow.md` (stage 4 — the runtime is hc, not herdr); the spawn/startup-handoff sections shrink substantially (no agent attach, no generation probes), hc's `run`/`send`/`wait`/`read` contract replaces them, and the Herdr appendix plus the Rex viewer notes stay so `ak docs show herdr-workflow` still resolves |
| `docs/reporting-model.md` | 6 | the "built on commands that exist in herdr 0.7.3" paragraph becomes a backend-neutral description with a Rex note on `program_status` acceptance |
| `docs/supervision-model.md` | 4 | `primary-set` description (self-registration), peek/close wording |
| `docs/delivery-protocol.md` | 4 | `AK_BACKEND` values and default, exit-code notes, meta write ordering, dead-target note |
| `docs/crew-status-panel.md` | 15 | status vocabulary (`error` added, `pending` gone), data source (`rex do -e` batch), identity rule (block label + id rather than agent name) |
| `docs/roles-model.md` | 1 | the Backend section: two backends, per-crew selection |
| `docs/vcs-workflow.md` | 1 | "closes the Herdr tab" → "closes the crew window" |
| `docs/safety-model.md` | 2 | "visible in Herdr" → the active backend |
| `docs/deterministic-workflow.md` | 1 | "visible Herdr tabs" phrasing |
| `docs/onboarding.md` | 2 | install/prereq list, `primary-set` wording |
| `README.md` | 4 | feature list, doc index, prior-art note |
| `shared.md` | 3 | "the user prefers Herdr" and the parallel-work bullet |
| `.agents/skills/crew-delegation/SKILL.md` | 1 | description mentions Herdr-visible crews |

Research notes (`docs/research-notes*.md`, 60 refs) are historical records and should
**not** be rewritten; they describe work done under Herdr and stay accurate as history.

## Rollback

Rollback is per crew and per invocation, not per machine.

- **Per crew.** Meta records `backend=hc|rex|herdr`. Any crew-scoped operation reads it, so
  a crew spawned under Herdr is still peeked, steered, and finished through Herdr after the
  default flips to hc. No migration stage may rewrite existing crew metas.
- **Runtime and primary roll back separately.** That is the point of the
  [role split](#the-role-split-shape-c-forces): `AK_BACKEND=herdr ak crew-peek …` restores a
  crew operation without touching how the primary is woken, and re-running `ak primary-set`
  changes the wake target without touching the crew runtime. Neither can strand the other.
- **Per invocation.** `AK_BACKEND=herdr ak <command>` restores the old behaviour for a
  single command until stage 6 removes the branch.
- **Per registration.** `.agent-kit/primary` records the *primary's* backend (`rex` today).
  Rolling back means re-running `ak primary-set` from a Herdr pane (or from an hc terminal),
  which rewrites the file; it is a single small text file, so keeping a copy is trivial. An
  older `ak` reading a `backend=rex` file fails loudly (a `block:` id is not a Herdr pane) —
  never silently.
- **Per stage.** Stage 6 is the only destructive stage. Stages 1–5 are additive: no Herdr
  code path is deleted, so a `jj` revert of a single stage's change restores the previous
  behaviour with no data migration.
- **Data.** Nothing in `.agent-kit/crew/<slug>/` changes format except additive meta
  fields, so report.md, inbox, ring-state, state, cost.tsv, and chat.log stay readable in
  both directions.
- **Worst case.** If both hc and Rex are abandoned, the durable half of ak (reports, inbox,
  ladder, state, worktrees) is unaffected — it never depended on the multiplexer. Only
  spawn/peek/inject have to be re-pointed, which is exactly the coverage the migration is
  adding to the seam.

## VCS constraints (jj)

This repository is a jj repo (`repo_vcs` resolves `jj` from `.jj`), so the migration is
planned as one jj change per stage rather than a long-lived branch:

- One change per stage, described `agent-kit: rex migration stage N`, so a bad stage is
  abandoned independently.
- `crew_spawn`/`crew_finish` already use `jj workspace add` / `workspace forget` and
  record `jj_change` in meta (`bin/ak:1408-1416`, `bin/ak:1956-1970`). Nothing there
  touches the multiplexer, so the VCS half of the migration is a no-op — which is worth
  stating explicitly because `crew_finish` is the command most likely to be blamed for a
  failed teardown.
- `.jj` is a directory inside each workspace, and `crew_worktree_clean` already handles
  both shapes. The Rex stage must not add a `.rex`-style marker to worktrees;
  `.agent-kit/` is gitignored and is the right home for any new state.
- The doc itself is doc-only, so this crew's change stays empty apart from
  `docs/rex-migration.md`.

## Decisions needed

**Decision 0 gates the shape of the rest.** Everything tagged `[A]` below only makes sense
if the runtime stays Rex-native; `[C']` only under the recommended shape; `[both]` applies
either way.

0. **Runtime seam: hc or Rex?** Recommended: **C'** — hc runs crews, Rex is the view, ak
   keeps the wake contract. The alternative is Plan A (Rex-native crews, one window each),
   which is a bigger, more invented adapter and keeps crews natively visible in Rex. This
   is the one decision that changes the plan's shape.
0b. **Where does the primary process live?** Today: pi in a Rex block, woken by ak's Rex
   injector (recommended for now — no change to how the user works). The alternative makes
   the primary an hc terminal viewed through `hc attach`, which makes `hc send` the wake
   channel and deletes the Rex injector, but changes how the user launches and interacts
   with their main agent.

1. **`[C']` Test/core isolation.** Should ak's live tests use `HC_SESSION=<scratch>` (a
   private core, recommended — verified it creates a separate server process), or a named
   terminal inside the user's core? The former touches nothing of the user's.
2. **`[A]` Session convention.** One Rex session per project (recommended: `ak-<repo>`) or
   a shared `agent-kit` session, and what `crew-spawn` does when the caller is not in a Rex
   block. Under C' this question disappears: hc has no session layer, and `HC_SESSION` is
   for isolation only.
3. **`[both]` Registration model.** Zero-argument self-registration from the environment
   (`REX_BLOCK` now; `HC_TERMINAL_ID` if the primary moves under hc) — recommended — or an
   explicit target argument? And should ak re-register on primary session start and warn
   when a target has gone stale, rather than trusting the file? Recommended: self-register
   and warn.
4. **`[both]` Backend default after stage 2.** Auto-detect from `HC_TERMINAL_ID` /
   `REX_BLOCK` / `HERDR_PANE_ID` (recommended) or require an explicit `AK_BACKEND` /
   `ak init --backend`? A per-repo persisted choice would add a file to `.agent-kit/`.
5. **`[both]` Herdr compat lifetime.** How long `AK_BACKEND=herdr` keeps working, and what
   confirms "no live Herdr crews" before stage 6.
6. **`[both]` Notifications.** Is a macOS `osascript display notification` acceptable as the
   fallback (appears as "Script Editor", no custom sound), or are notifications dropped in
   favour of the inbox/state file? Note hc's parent-agent notes are *not* a substitute:
   they only exist when the parent is an hc agent, and they carry no record.
7. **`[C']` Blocked crews.** `hc send` refuses a `blocked` target unless `--force`
   (recommended: never force; escalate `blocked` to the primary). Confirm this replaces
   ak's current blind re-ring.
8. **`[both]` Raw-pane wake fallback.** Remove it entirely, or gate it behind an explicit
   `AK_WAKE_RAW_FALLBACK=1`? It typed this crew's report into an nvim buffer in a staging
   terraform checkout and returned success. It affects Herdr today, not only Rex, so it is
   arguably a bug fix to ship before the migration — but it changes documented behaviour in
   `docs/reporting-model.md`.
9. **`[C']` Crew visibility model.** Viewers only (`ak crew-view` opens an `hc attach`
   block per crew — recommended), or keep Plan A's native Rex window per crew alongside hc
   runtime (two views, more code)? And is a read-only `--observe` viewer enough for the
   user's supervision habit, or do they want to type into a crew from Rex?
10. **`[A]` Crew placement and `--keep-open`**, if Plan A is chosen: one Rex window per crew
    (recommended) and `--keep-open` so crash evidence survives. Under C' the equivalents are
    `hc --keep` (replace a lost program with a shell, never re-run it) and `--rm` on exit —
    both are user-facing policy choices.

## Evidence

Read-only verification against the live server (`pid 76927`, api revision 0). Nothing
was killed, closed, or resized; the only writes were to a throwaway session
`ak-rexmig-probe`/`ak-rexmig-probe2`, both removed with `rex kill` (session list
returned to `mesh`, `craft`, `gateway`).

```sh
$ rex version
rex 0.0.1793645657-gd018d2
api: revision 10 (supports 0 to 10)

$ rex whoami
you: uid 503 over unix, acting as dat.nguyen
version: 0.0.1793131181-gdd9a20
api: revision 0 (supports 0 to 0)
sessions: 3

$ rex ls
LABEL    ID
mesh     0b7dc3
craft    ab6e0f
gateway  eaaece

$ rex block call -b 7305a2 program_status
{"records":[{"state":"done","app":"pi","effective_app":"pi", ...}]}

$ rex block inspect 7305a2 --json | jq -r '.api.events | keys[]'
bell child_exited clipboard_written desktop_notification process_changed
program_status_changed program_status_removed progress_report pwd_changed
selection_copied size_changed title_changed url_clicked

$ rex capture -b 000000; echo $?
Error: block target "000000" not found
3

$ rex window new -s ak-rexmig-probe 'crew-probe2' -c /tmp --json -- sh -c 'echo winnew-marker; sleep 120'
{"window_id":"window:01a1afc1-…","block_ids":["block:01a1afc1-…"],"revision":9}

$ rex block call -s ak-rexmig-probe2 -b <block> process   # after `sh -c 'exit 3'` with --keep-open
{"last_exit":{"exit_code":3,"error":"exit status 3"},"home":"/Users/dat.nguyen"}

$ rex do -s mesh -e '<script: session.view + block.method program_status per block>' --json
[{"label":"shell","state":"done"},{"label":"shell","state":"none"}, …]   # 12 blocks, one connection

$ rex do -e 'local e = rex.wait("program_status_changed", {block_id="block:…"}, 2); return {hit = e ~= nil}' --json
{"hit": false}      # real time 2.042s
```

Also checked: `rex --help`, `rex ls|send|send-key|capture|split|run|new|kill|focus --help`,
`rex block --help`, `rex block ls|inspect|call --help`, `rex window --help`,
`rex actions`, `rex -C 29be10 actions` (no notification action),
`rex api list`, `rex api describe session.list_blocks|target.resolve|
com.superlogical.terminal.program_status|block.method`, `rex events --help`,
`rex wait --help`, `rex do --help`, `rex skill show`, `rex skill status`.

### hc (herdr-core) evaluation

`hc 0.1.16` (a 5.9 MB Mach-O at `~/.local/bin/herdr-core`), zero terminals before and after.
Every probe was `hc run --bg`, and every terminal was removed again — `hc ls` and
`hc ls --all` both returned `{"terminals":[]}` afterwards. No user terminal was attached to,
labelled, killed, or removed, and nothing under `~/.config/herdr-core/` was touched.

```sh
$ hc --version
hc 0.1.16
$ hc ls --json
{"hidden_finished":0,"terminals":[]}
$ hc templates
{"templates":[]}          # no templates installed
$ hc server status
{"core":{"name":"itvn004144-mac",...},"live":0,"pid":58406,"uptime_ms":194880288,"version":"0.1.16"}

# spawn: one call, name is identity, labels are free-form
$ hc run --bg --name ak-rexmig-child --cwd /tmp --label ak=rexmig --json -- sh -c 'echo ak-rexmig-marker; sleep 60'
{"address":"t1z","agent":"sh","cwd":"/tmp","name":"ak-rexmig-child","state":"live","turn":0}

# facts: status vocabulary, parent linkage, keep/notify flags
$ hc get ak-rexmig-child --json
{"address":"t1z",...,"keep":false,"labels":{"ak":"rexmig"},"name":"ak-rexmig-child",
 "notify":true,"parent":null,"state":"live","status":null,"turn":0}

$ hc read --lines 20 ak-rexmig-child
ak-rexmig-marker

$ hc wait ak-rexmig-child --output ak-rexmig-marker --timeout 3
{"children":[],"ended":false,"reason":"timeout","terminal":"t1z",...}   # real 3.014s

$ hc ls --label crew=rex-migration --json     # one call for a filtered crew list
{"hidden_finished":1,"terminals":[]}

# addressing from outside a terminal: this shell is not an hc terminal (parent:null) yet drives them
$ hc send ak-rexmig-nope x; echo $?          # not_found
3
$ hc wait --children all; echo $?            # needs_target (also accepts a named parent)
7

# parent/child: spawned from inside another hc terminal
$ hc send ak-rexmig-parent 'hc run --bg --name ak-rexmig-kid -- sh -c "sleep 2; echo kid-done"'
$ hc get ak-rexmig-kid --json | jq '{parent,die_with_parent,notify,state,exit_code}'
{"parent":"t20","die_with_parent":true,"notify":true,"state":"finished","exit_code":0}
# after kid and a second kid exiting 3, the plain-shell parent received NO note:
$ hc read --lines 40 ak-rexmig-parent
t21 started
sh-5.3$ ... hc run --bg --name ak-rexmig-kid2 ...
t22 started
sh-5.3$

# a private core for tests
$ HC_SESSION=ak-rexmig-sid hc server status --json | jq .pid    # 19157, not the user's 58406
$ HC_SESSION=ak-rexmig-sid hc server stop                       # {"stopped":true}

# the viewer path shape C' depends on: a Rex block as an hc client
$ rex run -s ak-rexmig-probe3 --label hcviewer2 --keep-open --json -- ~/.local/bin/hc attach ak-rexmig-viewed
$ rex capture -s ak-rexmig-probe3 -b <block> --trim | tail -1
VIEWED-MARKER-from-hc                                          # Rex renders the hc terminal
$ rex send -s ak-rexmig-probe3 -b <block> 'echo typed-through-attach'; rex send-key ... enter
$ hc read --lines 10 ak-rexmig-viewed | tail -1
echo typed-through-attach                                      # input flows back to hc
```

Also checked: `hc --help`, `hc --skill` (full manual), `hc run|send|wait|attach|get|read|
label|ls|events|connect|machine|update|schema --help`, `herdr-app --skill`, `herdr --version`
(0.9.5), `herdr-app --version` (0.1.11), and `hc schema` (OpenRPC: 32 methods, `rpc.discover`,
`Terminal` schema with `parent`, `notify`, `die_with_parent`, `status`, `reported`, `turn`).

One environment note: `hc` is not on `PATH` inside a Rex block (the same class of problem as
`rex` outside a Rex block), so the adapter must resolve an absolute path or rely on the
caller's environment — verified by the first attach probe failing with `command not found: hc`
and succeeding with `~/.local/bin/hc`.
