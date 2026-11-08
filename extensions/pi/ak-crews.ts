import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { dirname, join } from "node:path";
import type { ExtensionAPI, ExtensionContext, Theme, ThemeColor } from "@earendil-works/pi-coding-agent";
import { truncateToWidth, visibleWidth } from "@earendil-works/pi-tui";

// ak-crews: read-only view of the ak crew record (`.ak/crew/*`) inside pi.
// The footer already renders extension status text, but nothing showed which
// crews exist while one was running. This extension reads meta, brief.md, log
// and inbox/ and renders a compact footer segment plus a `/crews` overlay that
// can focus a crew's rex block.
//
// The overlay is a framed panel, one line per crew plus its wrapped objective;
// the record behind the line (worktree, changes, newest log line, flags) is
// only shown for the selected row, so a long crew list stays scannable.
//
// The same frame also has a pinned form: `/crews` toggles a widget above the
// editor that lists the crews without a cursor or a detail block, and
// `/crews list` opens the navigable overlay. While the pinned panel is on the
// footer segment is cleared, so crew state is never reported twice.
//
// Scope is per session: a crew's `meta.parent` is the spawning pi session id,
// so only this session's crews show by default. Another session's crews (and
// legacy crews with no parent) are counted in the title and reachable through
// `/crews all`, where they render dim after ours.
//
// Refresh discipline is load-bearing: crew-status.ts was deleted because it
// polled crew state on a timer. This file refreshes only on session_start,
// tool_result and agent_end, plus once when `/crews` opens. Nothing here
// schedules a timer for crew state. Subprocesses (jj/git change summaries and
// rex focus) run in the command handler and are cached for that one overlay
// open, so render() only formats strings.

const STATE_RANK: Record<string, number> = { running: 0, "spawn-failed": 1, done: 2 };

const WIDGET_KEY = "ak-crews";

// Our states are ak's, not the retired panel's vocabulary: map onto the words
// it used so the colour discipline stays the same.
const STATE_STATUS: Record<string, string> = {
    running: "working",
    "spawn-failed": "error",
    done: "done",
};

const STATUS_WORD: Record<string, string> = {
    working: "working",
    idle: "idle",
    blocked: "blocked",
    pending: "starting",
    done: "done",
    unknown: "unknown",
    error: "error",
};

const STATUS_COLOR: Record<string, ThemeColor> = {
    working: "success",
    idle: "muted",
    blocked: "warning",
    pending: "dim",
    done: "dim",
    unknown: "warning",
    error: "warning",
};

const DETAIL_INDENT = "     ";
const OBJECTIVE_INDENT = "   ↳ ";
const OBJECTIVE_CONTINUATION = "     ";

interface CrewRow {
    name: string;
    role: string;
    state: string;
    /** `meta.parent`: the PI_SESSION_ID of the session that ran `ak spawn`. */
    parent: string;
    /** Set by the view: belongs to another session (or none), shown dim in `all`. */
    other: boolean;
    startedAtMs?: number;
    stateChangedAtMs?: number;
    objective: string;
    worktree: string;
    target: string;
    changes: string;
    lastEvent: string;
    flags: string[];
}

// Mirrors bin/ak's ak_root for the extension's cwd: AK_ROOT first, then walk up
// for a `.ak/primary` file or `.ak/crew` directory. Without one of those there
// is no crew record to read, so no jj/git fallback is needed.
function akRoot(cwd: string): string | undefined {
    const override = (process.env.AK_ROOT ?? "").trim();
    if (override !== "") return override;
    let dir = cwd;
    for (let i = 0; i < 64; i++) {
        if (existsSync(join(dir, ".ak", "primary")) || existsSync(join(dir, ".ak", "crew"))) return dir;
        const parent = dirname(dir);
        if (parent === dir) return undefined;
        dir = parent;
    }
    return undefined;
}

function readMeta(file: string): Record<string, string> {
    let text = "";
    try {
        text = readFileSync(file, "utf8");
    } catch {
        return {};
    }
    const fields: Record<string, string> = {};
    for (const line of text.split("\n")) {
        const eq = line.indexOf("=");
        if (eq > 0) fields[line.slice(0, eq).trim()] = line.slice(eq + 1).trim();
    }
    return fields;
}

// meta is rewritten by `ak_meta_set` whenever the state changes, so its mtime
// is the honest "in this state since" clock without yet another timer.
function metaMtimeMs(file: string): number | undefined {
    try {
        return statSync(file).mtimeMs;
    } catch {
        return undefined;
    }
}

function parseIsoMs(value: string | undefined): number | undefined {
    if (!value) return undefined;
    const ms = Date.parse(value);
    return Number.isFinite(ms) ? ms : undefined;
}

function pad2(n: number): string {
    return n < 10 ? `0${n}` : String(n);
}

// Elapsed since the crew started: `MM:SS`, or `H:MM:SS` past an hour.
function formatElapsed(ms: number): string {
    if (!Number.isFinite(ms) || ms < 0) ms = 0;
    const totalSec = Math.floor(ms / 1000);
    const hours = Math.floor(totalSec / 3600);
    const mins = Math.floor((totalSec % 3600) / 60);
    const secs = totalSec % 60;
    if (hours > 0) return `${hours}:${pad2(mins)}:${pad2(secs)}`;
    return `${pad2(mins)}:${pad2(secs)}`;
}

// Time in the current state, compactly: `4s`, `1m05s`, then `MM:SS`.
function formatAge(ms: number): string {
    if (!Number.isFinite(ms) || ms < 0) ms = 0;
    const totalSec = Math.floor(ms / 1000);
    if (totalSec < 60) return `${totalSec}s`;
    if (totalSec < 3600) return `${Math.floor(totalSec / 60)}m${pad2(totalSec % 60)}s`;
    return formatElapsed(ms);
}

// First non-empty line under `## Objective`, stopping at the next heading. The
// brief is written by `ak spawn`; other sections are not a summary.
function briefObjective(file: string): string {
    let text = "";
    try {
        text = readFileSync(file, "utf8");
    } catch {
        return "";
    }
    const lines = text.split("\n");
    const at = lines.findIndex((line) => /^##\s+objective\b/i.test(line));
    if (at < 0) return "";
    for (const line of lines.slice(at + 1)) {
        if (/^#{1,6}\s/.test(line)) break;
        const trimmed = line.trim();
        if (trimmed !== "") return trimmed.replace(/^\*\*|\*\*$/g, "");
    }
    return "";
}

// Unread = message files directly in inbox/; `inbox/handled/` is the ack.
function unreadCount(inbox: string): number {
    try {
        return readdirSync(inbox, { withFileTypes: true }).filter((entry) => entry.isFile() && entry.name.endsWith(".md")).length;
    } catch {
        return 0;
    }
}

function lastLogLine(file: string): string {
    let text = "";
    try {
        text = readFileSync(file, "utf8");
    } catch {
        return "";
    }
    const lines = text.split("\n").filter((line) => line.trim() !== "");
    return lines.length > 0 ? lines[lines.length - 1]!.trim() : "";
}

function readCrews(root: string): CrewRow[] {
    const crewDir = join(root, ".ak", "crew");
    let names: string[];
    try {
        names = readdirSync(crewDir, { withFileTypes: true })
            .filter((entry) => entry.isDirectory())
            .map((entry) => entry.name);
    } catch {
        return [];
    }

    const rows: CrewRow[] = names.map((name) => {
        const dir = join(crewDir, name);
        const metaFile = join(dir, "meta");
        const meta = readMeta(metaFile);
        const flags: string[] = [];
        const unread = unreadCount(join(dir, "inbox"));
        if (unread > 0) flags.push(`unread:${unread}`);
        return {
            name,
            // `ak spawn` records the agent command, not a role title; show it so
            // `(pi)` says what is actually running the crew.
            role: meta.agent && meta.agent !== "" ? meta.agent : "crew",
            state: meta.state ?? "unknown",
            parent: meta.parent ?? "",
            other: false,
            startedAtMs: parseIsoMs(meta.started_at),
            stateChangedAtMs: metaMtimeMs(metaFile),
            objective: briefObjective(join(dir, "brief.md")),
            worktree: meta.worktree ?? join(root, ".ak", "worktrees", name),
            target: meta.target ?? "",
            changes: "",
            lastEvent: lastLogLine(join(dir, "log")),
            flags,
        };
    });

    rows.sort(
        (a, b) =>
            (STATE_RANK[a.state] ?? 3) - (STATE_RANK[b.state] ?? 3) ||
            (a.startedAtMs ?? 0) - (b.startedAtMs ?? 0) ||
            a.name.localeCompare(b.name),
    );
    return rows;
}

// The default view is this session's crews only: `meta.parent` is written by
// `ak spawn` from the spawning session's PI_SESSION_ID. A crew with another
// parent, or none at all (legacy crews from before the field existed), is out
// of the default view and counts as "other". `/crews all` appends those rows,
// dim and after ours, so the record stays reachable without being in the way.
interface CrewView {
    rows: CrewRow[];
    others: number;
}

function selectRows(rows: CrewRow[], sessionId: string | undefined, showAll: boolean): CrewView {
    const mine: CrewRow[] = [];
    const others: CrewRow[] = [];
    for (const row of rows) {
        if (sessionId !== undefined && sessionId !== "" && row.parent === sessionId) mine.push(row);
        else others.push(row);
    }
    return {
        rows: showAll ? [...mine, ...others.map((row) => ({ ...row, other: true }))] : mine,
        others: others.length,
    };
}

function statusText(rows: CrewRow[], others = 0): string | undefined {
    if (rows.length === 0) {
        // Silence would read as "no crews anywhere"; say why the scope is empty
        // when other sessions do have crews.
        if (others === 0) return undefined;
        return `crews: none this session (${others} other session${others === 1 ? "" : "s"}; /crews all)`;
    }
    const counts = new Map<string, number>();
    for (const row of rows) counts.set(row.state, (counts.get(row.state) ?? 0) + 1);
    const parts = [...counts.entries()]
        .sort((a, b) => (STATE_RANK[a[0]] ?? 3) - (STATE_RANK[b[0]] ?? 3) || a[0].localeCompare(b[0]))
        .map(([state, count]) => `${count} ${state}`);
    return `crews: ${rows.length} (${parts.join(", ")})`;
}

function readTransport(root: string): string {
    try {
        return readFileSync(join(root, ".ak", "transport"), "utf8").trim() || "hc";
    } catch {
        return "hc";
    }
}

// The only subprocess calls for crew state: run once per overlay open, never
// from render(). A jj worktree reports its stat summary's last line (the
// totals); a git worktree reports how many paths `status --short` lists.
async function changeSummary(pi: ExtensionAPI, worktree: string): Promise<string> {
    if (!existsSync(worktree)) return "worktree missing";
    try {
        if (existsSync(join(worktree, ".jj"))) {
            const result = await pi.exec("jj", ["diff", "--stat"], { cwd: worktree, timeout: 4000 });
            if (result.code !== 0) return "jj failed";
            const lines = result.stdout.split("\n").map((line) => line.trim()).filter((line) => line !== "");
            return lines.length > 0 ? lines[lines.length - 1]! : "no changes";
        }
        const result = await pi.exec("git", ["status", "--short"], { cwd: worktree, timeout: 4000 });
        if (result.code !== 0) return "git failed";
        const count = result.stdout.split("\n").filter((line) => line.trim() !== "").length;
        return count === 0 ? "clean" : `${count} changed file${count === 1 ? "" : "s"}`;
    } catch {
        return "unavailable";
    }
}

// Enter is read-only: focus the crew's rex block so the user lands in its pane.
// No input, no injected message, no `ak send`.
async function focusCrew(pi: ExtensionAPI, ctx: ExtensionContext, row: CrewRow, transport: string): Promise<void> {
    if (row.target === "") {
        ctx.ui.notify(`Crew ${row.name} has no target in its meta; nothing to focus.`, "warning");
        return;
    }
    if (transport !== "rex") {
        ctx.ui.notify(`Crew ${row.name} targets ${row.target} on transport ${transport}; the jump needs rex.`, "warning");
        return;
    }
    const match = /^session:(.+?)@block:(.+)$/.exec(row.target);
    if (!match) {
        ctx.ui.notify(`Crew ${row.name} has an unparsable target: ${row.target}`, "warning");
        return;
    }
    const session = match[1]!;
    const block = match[2]!;
    try {
        const result = await pi.exec("rex", ["focus", block, "-s", session], { timeout: 5000 });
        if (result.code !== 0) {
            const reason = result.stderr.trim().split("\n").pop() || `rex exited ${result.code}`;
            ctx.ui.notify(`Could not focus ${row.name} (block ${block}): ${reason}`, "error");
        }
    } catch {
        ctx.ui.notify(`Could not run rex to focus ${row.name} (block ${block}).`, "error");
    }
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

function statusForState(state: string): string {
    return STATE_STATUS[state] ?? "unknown";
}

function statusWordFor(status: string): string {
    return STATUS_WORD[status] ?? status;
}

function statusColorFor(status: string): ThemeColor {
    return STATUS_COLOR[status] ?? "muted";
}

/** Strip markdown emphasis and normalize whitespace for display. */
function normalizeText(text: string): string {
    return text.replace(/\*\*/g, "").replace(/`/g, "").replace(/\s+/g, " ").trim();
}

// Where to break a word that is wider than the line: prefer a path/identifier
// separator so a worktree path breaks between segments, not mid-token.
function breakPoint(word: string, width: number): number {
    let index = 0;
    let used = 0;
    for (const char of word) {
        const charWidth = visibleWidth(char);
        if (used + charWidth > width) break;
        used += charWidth;
        index += char.length;
    }
    const prefix = word.slice(0, index);
    for (const separator of ["/", "-", "_", "."]) {
        const at = prefix.lastIndexOf(separator);
        if (at > 0) return at + 1;
    }
    return Math.max(1, index);
}

/** Wrap text by terminal display width without dropping any characters. */
function wrapText(text: string, width: number): string[] {
    if (width <= 0) return [text];
    const lines: string[] = [];
    let line = "";
    for (const word of text.split(" ")) {
        if (!word) continue;
        const candidate = line ? `${line} ${word}` : word;
        if (visibleWidth(candidate) <= width) {
            line = candidate;
            continue;
        }
        if (line) lines.push(line);
        line = word;
        while (visibleWidth(line) > width) {
            const at = breakPoint(line, width);
            lines.push(line.slice(0, at));
            line = line.slice(at);
        }
    }
    if (line) lines.push(line);
    return lines;
}

/** Fit `left` and `right` between two edge glyphs, filling the gap with `fill`. */
function frameLine(width: number, left: string, right: string, leftEdge: string, rightEdge: string, fill: string, preserveLeft = false): string {
    const inner = Math.max(0, width - 2);
    let l = left;
    let r = right;
    // `>=` keeps one cell of air between the two fields: when the terminal is
    // too narrow the right field is trimmed, never glued to the crew name.
    while (visibleWidth(l) + visibleWidth(r) >= inner && visibleWidth(preserveLeft ? r : l) > 0) {
        if (preserveLeft) {
            r = truncateToWidth(r, Math.max(0, visibleWidth(r) - 1), "");
        } else {
            l = truncateToWidth(l, Math.max(0, visibleWidth(l) - 1), "");
        }
    }
    const gap = Math.max(0, inner - visibleWidth(l) - visibleWidth(r));
    return leftEdge + l + fill.repeat(gap) + r + rightEdge;
}

/** The crew's objective, wrapped under its row and dimmed. */
function objectiveLines(row: CrewRow, width: number, theme: Theme): string[] {
    const objective = normalizeText(row.objective);
    if (objective === "") return [];
    // -4 keeps the two frame edges plus the one-cell gap frameLine preserves.
    const avail = Math.max(1, width - visibleWidth(OBJECTIVE_INDENT) - 4);
    return wrapText(objective, avail).map((part, index) => {
        const text = `${index === 0 ? OBJECTIVE_INDENT : OBJECTIVE_CONTINUATION}${part}`;
        return frameLine(width, " " + theme.fg("dim", text), "", "│", "│", " ");
    });
}

/** The selected row's record: the detail that used to be on every row. */
function detailLines(row: CrewRow, width: number, theme: Theme): string[] {
    const fields: Array<[string, string]> = [
        ["worktree", row.worktree],
        ["changes", row.changes],
        ["last log", row.lastEvent],
        ["flags", row.flags.join(" ")],
    ];
    const lines: string[] = [];
    for (const [label, value] of fields) {
        const text = normalizeText(value);
        if (text === "") continue;
        const prefix = `${DETAIL_INDENT}${label.padEnd(8)} `;
        const avail = Math.max(1, width - visibleWidth(prefix) - 4);
        wrapText(text, avail).forEach((part, index) => {
            const body = `${index === 0 ? prefix : " ".repeat(visibleWidth(prefix))}${part}`;
            lines.push(frameLine(width, " " + theme.fg("dim", body), "", "│", "│", " "));
        });
    }
    return lines;
}

// Pure formatting over the snapshot taken when the overlay opened (or the
// pinned panel refreshed); `now` is captured once so every row ages against
// the same clock. `selected` is the overlay's cursor: only then do rows carry
// the marker, the detail block and the key hint. The pinned panel passes no
// selection and renders the same frame without them. `others` and `showAll`
// only feed the title suffix that says how many crews the scope is hiding.
interface PanelOptions {
    selected?: number;
    others?: number;
    showAll?: boolean;
}

function renderPanel(rows: CrewRow[], width: number, theme: Theme, now: number, options: PanelOptions = {}): string[] {
    // Nothing to show: render no panel at all (no border, no note) so an empty
    // fleet takes zero vertical space instead of an empty box.
    if (width <= 2 || rows.length === 0) return [];

    const { selected, others = 0, showAll = false } = options;
    const running = rows.filter((row) => row.state === "running").length;
    const count = running > 0 ? `${running} running` : `${rows.length} crew${rows.length === 1 ? "" : "s"}`;
    const hidden =
        others > 0
            ? theme.fg("dim", ` · ${others} other session${others === 1 ? "" : "s"} ${showAll ? "(all)" : "(/crews all)"}`)
            : "";
    const title = theme.fg("accent", theme.bold("Crews"));
    const lines: string[] = [frameLine(width, `─ ${title} `, ` ${theme.fg("muted", count)}${hidden} ─`, "┌", "┐", "─")];

    rows.forEach((row, index) => {
        const isSelected = selected === index;
        const status = statusForState(row.state);
        const elapsed = row.startedAtMs === undefined ? "-" : formatElapsed(now - row.startedAtMs);
        const age = row.stateChangedAtMs === undefined ? "-" : formatAge(now - row.stateChangedAtMs);

        // Another session's crew is dim end to end: reachable, not in the way.
        const left =
            ` ${isSelected ? "▸" : " "} ` +
            theme.fg("dim", elapsed) +
            "  " +
            theme.fg(row.other ? "dim" : isSelected ? "accent" : "text", row.name) +
            " " +
            theme.fg(row.other ? "dim" : "muted", `(${row.role})`);
        const word = statusWordFor(status);
        const right = theme.fg(row.other ? "dim" : statusColorFor(status), word) + theme.fg("dim", ` · ${age}`) + " ";

        // Preserve the crew identity; trim the status/age only when the
        // terminal is too narrow to fit both fields.
        lines.push(frameLine(width, left, right, "│", "│", " ", true));
        lines.push(...objectiveLines(row, width, theme));
        if (isSelected) lines.push(...detailLines(row, width, theme));
    });

    lines.push(frameLine(width, "─", "─", "└", "┘", "─"));
    if (selected !== undefined) lines.push(theme.fg("dim", "up/down move · enter focus terminal · esc close"));
    return lines.map((line) => truncateToWidth(line, width));
}

// `AK_CREWS_PANEL=1` starts a session with the pinned panel on; anything else,
// including unset, starts it off. The toggle itself lives in memory only: a
// `/reload` re-evaluates this default instead of restoring hidden state.
function panelEnabledByEnv(): boolean {
    const raw = (process.env.AK_CREWS_PANEL ?? "").trim().toLowerCase();
    return raw === "1" || raw === "true" || raw === "on" || raw === "yes";
}

export default function akCrews(pi: ExtensionAPI) {
    let lastStatus: string | undefined;
    let statusSet = false;
    let panelOn = panelEnabledByEnv();
    // `/crews all`: reach other sessions' crews without putting them in the
    // way. In memory like the panel toggle.
    let showAll = false;
    // Resolved once per session from ctx, never per render.
    let sessionId: string | undefined;
    let sessionKnown = false;

    function currentSessionId(ctx: ExtensionContext): string | undefined {
        if (!sessionKnown) {
            sessionId = ctx.sessionManager.getSessionId();
            sessionKnown = true;
        }
        return sessionId;
    }

    function allRows(ctx: ExtensionContext): CrewRow[] {
        const root = akRoot(ctx.cwd);
        return root ? readCrews(root) : [];
    }

    function sessionView(ctx: ExtensionContext): CrewView {
        return selectRows(allRows(ctx), currentSessionId(ctx), showAll);
    }

    function otherSessionsNote(others: number): string {
        return others === 1 ? "1 from another session" : `${others} from other sessions`;
    }

    // One refresh pass owns both surfaces: the footer segment (off state only)
    // and the pinned widget. No subprocess here: the panel shows the record,
    // never change counts, and it is rebuilt only on the event hooks or a
    // toggle, never on a timer.
    function refresh(ctx: ExtensionContext) {
        if (!ctx.hasUI) return;
        const view = sessionView(ctx);

        // The pinned panel already says all of it, so the footer segment owns
        // the off state only: exactly one place shows crew state at a time.
        const text = panelOn ? undefined : statusText(view.rows, view.others);
        // Write once even when there is nothing to show, so a crew directory
        // that disappears clears the segment instead of leaving it stale.
        if (!statusSet || text !== lastStatus) {
            statusSet = true;
            lastStatus = text;
            ctx.ui.setStatus(WIDGET_KEY, text);
        }

        if (!panelOn || view.rows.length === 0) {
            ctx.ui.setWidget(WIDGET_KEY, undefined);
            return;
        }

        const now = Date.now();
        ctx.ui.setWidget(WIDGET_KEY, (_tui: unknown, theme: Theme) => {
            let cachedWidth: number | undefined;
            let cachedLines: string[] | undefined;
            return {
                render(width: number): string[] {
                    if (!cachedLines || cachedWidth !== width) {
                        cachedWidth = width;
                        cachedLines = renderPanel(view.rows, width, theme, now, { others: view.others, showAll });
                    }
                    return cachedLines;
                },
            };
        });
    }

    // Both directions notify with the state they left the panel in, and off
    // always clears the widget by key so a reload cannot leave an orphan.
    function setPanel(ctx: ExtensionContext, on: boolean) {
        if (!ctx.hasUI) {
            ctx.ui.notify("The ak crews panel needs an interactive UI; /crews list prints the one-liner.", "info");
            return;
        }
        panelOn = on;
        // Force the footer segment to follow the toggle instead of waiting for
        // the next event to notice the panel appeared or vanished.
        lastStatus = undefined;
        statusSet = false;
        refresh(ctx);
        const view = sessionView(ctx);
        if (on && view.rows.length === 0) {
            ctx.ui.notify(
                view.others > 0
                    ? `ak crews panel on, but this session has no crews (${otherSessionsNote(view.others)}; /crews all).`
                    : "ak crews panel on, but there are no crews to show.",
                "info",
            );
            return;
        }
        ctx.ui.notify(on ? `ak crews panel on: ${statusText(view.rows, view.others) ?? "no crews"}.` : "ak crews panel off; the footer shows the crew one-liner.", "info");
    }

    function setAll(ctx: ExtensionContext, on: boolean) {
        showAll = on;
        refresh(ctx);
        const view = sessionView(ctx);
        if (on) {
            ctx.ui.notify(
                view.others > 0
                    ? `ak crews: showing all crews (${otherSessionsNote(view.others)}).`
                    : "ak crews: showing all crews (none from other sessions).",
                "info",
            );
            return;
        }
        ctx.ui.notify(
            view.others > 0
                ? `ak crews: showing this session only (${otherSessionsNote(view.others)} hidden; /crews all).`
                : "ak crews: showing this session only.",
            "info",
        );
    }

    pi.registerCommand("crews", {
        description: "Toggle the ak crews panel; /crews list opens the overlay; /crews all shows other sessions",
        handler: async (args, ctx) => {
            const mode = (args ?? "").trim().toLowerCase();

            if (mode === "on" || mode === "off") {
                setPanel(ctx, mode === "on");
                return;
            }
            if (mode === "all") {
                setAll(ctx, !showAll);
                return;
            }
            if (mode === "") {
                setPanel(ctx, !panelOn);
                return;
            }
            if (mode !== "list") {
                ctx.ui.notify(`Unknown argument "${mode}"; use /crews, /crews on, /crews off, /crews list or /crews all.`, "warning");
                return;
            }

            const root = akRoot(ctx.cwd);
            const rows = allRows(ctx);
            const view = selectRows(rows, currentSessionId(ctx), showAll);
            refresh(ctx);

            if (!root || rows.length === 0) {
                ctx.ui.notify(root ? `No crews in ${root}/.ak/crew.` : `No ak repo: no .ak/crew/ under ${ctx.cwd}.`, "info");
                return;
            }
            if (view.rows.length === 0) {
                // Only other sessions' crews exist: say so instead of pretending
                // the repo is empty.
                ctx.ui.notify(`No crews in this session (${otherSessionsNote(view.others)}; /crews all).`, "info");
                return;
            }
            if (ctx.mode !== "tui") {
                ctx.ui.notify(statusText(view.rows, view.others) ?? "No crews.", "info");
                return;
            }

            // One snapshot per open: subprocesses run here, render() formats it.
            // Summaries cover every row because `a` can reveal the others.
            const snapshot: CrewRow[] = [];
            for (const row of rows) snapshot.push({ ...row, changes: await changeSummary(pi, row.worktree) });
            const transport = readTransport(root);
            const now = Date.now();

            let selected = 0;
            await ctx.ui.custom<void>(
                (tui, theme, keybindings, done) => {
                    let view: CrewView = selectRows(snapshot, currentSessionId(ctx), showAll);
                    let cachedWidth: number | undefined;
                    let cachedLines: string[] | undefined;
                    const invalidate = () => {
                        cachedWidth = undefined;
                        cachedLines = undefined;
                    };

                    return {
                        render(width: number): string[] {
                            if (cachedLines && cachedWidth === width) return cachedLines;
                            view = selectRows(snapshot, currentSessionId(ctx), showAll);
                            cachedWidth = width;
                            cachedLines = renderPanel(view.rows, width, theme, now, { selected, others: view.others, showAll });
                            return cachedLines;
                        },
                        handleInput(data: string): void {
                            const count = view.rows.length;
                            if (keybindings.matches(data, "tui.select.up") || data === "k") {
                                if (count > 0) selected = (selected - 1 + count) % count;
                            } else if (keybindings.matches(data, "tui.select.down") || data === "j") {
                                if (count > 0) selected = (selected + 1) % count;
                            } else if (data === "a") {
                                // Same scope flag as `/crews all`, so the panel
                                // follows what the overlay just showed.
                                showAll = !showAll;
                                view = selectRows(snapshot, currentSessionId(ctx), showAll);
                                selected = Math.min(selected, Math.max(0, view.rows.length - 1));
                            } else if (keybindings.matches(data, "tui.select.confirm")) {
                                const row = view.rows[selected];
                                if (!row) return;
                                done();
                                void focusCrew(pi, ctx, row, transport);
                                return;
                            } else if (keybindings.matches(data, "tui.select.cancel") || data === "q") {
                                done();
                                return;
                            } else {
                                return;
                            }
                            invalidate();
                            tui.requestRender();
                        },
                        invalidate,
                    };
                },
                { overlay: true, overlayOptions: { width: "86%", maxHeight: "80%", margin: 1 } },
            );
            // `a` inside the overlay changes the shared scope; push it to the
            // panel and footer once the overlay has closed.
            refresh(ctx);
        },
    });

    // Crew state refreshes on these events, on a toggle, and when the panel is
    // reinstalled; nothing here polls or schedules a timer. Each session starts
    // from the documented default (off unless AK_CREWS_PANEL is set) and
    // re-resolves which session's crews it owns.
    pi.on("session_start", (_event, ctx) => {
        panelOn = panelEnabledByEnv();
        sessionKnown = false;
        refresh(ctx);
    });
    pi.on("tool_result", (_event, ctx) => refresh(ctx));
    pi.on("agent_end", (_event, ctx) => refresh(ctx));
    // Clear by key so a reload cannot leave an orphan panel behind.
    pi.on("session_shutdown", (_event, ctx) => {
        if (!ctx.hasUI) return;
        ctx.ui.setWidget(WIDGET_KEY, undefined);
        ctx.ui.setStatus(WIDGET_KEY, undefined);
    });
}
