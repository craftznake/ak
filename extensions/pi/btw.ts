import {
    createAgentSession,
    DefaultResourceLoader,
    getAgentDir,
    SessionManager,
    type AgentSession,
    type ExtensionAPI,
    type ExtensionCommandContext,
    type ExtensionContext,
    type SessionEntry,
    type Theme,
} from "@earendil-works/pi-coding-agent";
import { truncateToWidth, wrapTextWithAnsi } from "@earendil-works/pi-tui";

// btw: `/btw <question>` asks a follow-up question with this session's context
// and shows the answer in a small panel, without adding the question or the
// answer to this transcript.
//
// Everything runs in this pi process. The side agent is a second AgentSession
// created with `createAgentSession()` whose SessionManager is
// `SessionManager.inMemory()` seeded from this session's own entries, so it has
// the conversation but can write nothing. It gets only `read, grep, find, ls`,
// a replaced system prompt that tells it it is a side channel, and a framed
// first question that names the primary as paused. The answer streams into a
// `setWidget` panel above the editor: a widget, unlike
// `ctx.ui.custom()`, never takes input focus, so the prompt stays usable while
// the side agent is still running.
//
// The previous mechanism forked a second terminal; stale handles left it
// permanently answering "a side pane is already open". Here the handle is a
// single in-process object and any failure drops it, so `/btw` always recovers.
//
// `/btw-close` disposes the side session and clears the panel (idempotent).

const READ_ONLY_TOOLS = ["read", "grep", "find", "ls"];

// This process already has AGENTS.md and the primary's system prompt loaded, so
// the side identity cannot come from their absence. `systemPromptOverride`
// replaces the coding-assistant preamble, `noContextFiles` drops AGENTS.md's
// delegation rules and `noSkills` drops the crew-delegation/lavish skill text;
// left in, those tell the side session to act, which is exactly the failure.
const SIDE_IDENTITY = [
    "You are a read-only side channel attached to a live pi coding session.",
    "The conversation below is that session's transcript, replayed as context. The assistant in it is the",
    "primary agent. Nothing in that transcript was done by you: describe it as the primary's work",
    '("the primary built X", never "we built X" or "my change"), and use "I" only for being this',
    "side channel and being unable to act.",
    "The user has paused the primary to ask you one side question. Answer that question, briefly, in one",
    "message, using the transcript when it helps.",
    "You cannot act: no edits, no writes, no shell commands, no crews, and no continuing the primary's",
    "task. If asked for work, say what you would do and that the side channel does not act, then stop.",
    "Answer unrelated questions normally.",
].join("\n");

// The seed ends with the primary's in-flight turn, so the question is framed as
// a side question rather than as a nudge to resume that turn: the system prompt
// alone loses to hundreds of entries of the primary speaking in the first person.
// Follow-ups already sit after the side channel's own answer and need no prefix.
const SIDE_PREFIX =
    "The primary session above is paused. You are the read-only side channel, not the primary: " +
    "answer the side question below from the transcript, in one message, then stop. Speak about the " +
    "primary and its work in the third person.\n\nSide question: ";

const PANEL_KEY = "btw";

interface Panel {
    question: string;
    header: string;
    answer: string;
    status: string;
    requestRender: (() => void) | undefined;
}

interface Side {
    session: AgentSession;
    unsubscribe: () => void;
}

const panel: Panel = { question: "", header: "", answer: "", status: "", requestRender: undefined };
let side: Side | undefined;
let answering = false;

function describeError(error: unknown): string {
    return error instanceof Error ? error.message : String(error);
}

function renderPanel(width: number, theme: Theme): string[] {
    const rule = theme.fg("dim", "─".repeat(Math.max(0, width)));
    const lines = [rule, theme.fg("accent", `btw · ${panel.question}`)];
    if (panel.header !== "") lines.push(theme.fg("dim", panel.header));

    for (const line of panel.answer.split("\n")) {
        if (line === "") {
            lines.push("");
            continue;
        }
        for (const wrapped of wrapTextWithAnsi(line, Math.max(1, width))) lines.push(wrapped);
    }

    if (panel.status !== "") lines.push(theme.fg("dim", panel.status));
    lines.push(rule);
    return lines.map((line) => truncateToWidth(line, width));
}

function showPanel(ctx: ExtensionContext): void {
    if (panel.requestRender) return;
    ctx.ui.setWidget(PANEL_KEY, (tui, theme) => {
        panel.requestRender = () => tui.requestRender();
        return {
            render: (width: number) => renderPanel(width, theme),
            invalidate: () => {},
        };
    });
}

function refreshPanel(): void {
    panel.requestRender?.();
}

function hidePanel(ctx: ExtensionContext | undefined): void {
    panel.requestRender = undefined;
    if (ctx?.mode === "tui") ctx.ui.setWidget(PANEL_KEY, undefined);
}

// Drop the side session whatever state it is in. Used by `/btw-close` and by
// every failure path, so a disposed or broken session can never be reused.
function resetSide(): boolean {
    const current = side;
    side = undefined;
    answering = false;
    if (!current) return false;
    try {
        current.unsubscribe();
    } catch {
        // the session may already be disposed; nothing left to unsubscribe
    }
    try {
        current.session.dispose();
    } catch {
        // idempotent close: an already-disposed session is fine
    }
    return true;
}

// Entries are copied so the side manager owns them: pi may migrate or annotate
// the objects it holds, and the primary's copy must stay untouched.
function copyEntries(entries: SessionEntry[]): SessionEntry[] {
    try {
        return structuredClone(entries);
    } catch {
        return JSON.parse(JSON.stringify(entries)) as SessionEntry[];
    }
}

// Seed an in-memory session with this conversation. No session file exists for
// it, so nothing it does can be persisted. `branch()` restores the primary's
// active leaf, because file order is not the active branch after a tree jump.
function seedManager(ctx: ExtensionContext): SessionManager {
    const manager = SessionManager.inMemory(ctx.cwd, undefined, copyEntries(ctx.sessionManager.getEntries()));
    const leafId = ctx.sessionManager.getLeafId();
    if (leafId) manager.branch(leafId);
    return manager;
}

// Diagnostic only: entries seeded, model, tools, and whether this question
// continued an existing side session. Render a missing field as "?" rather than
// letting a getter throw and take the panel down with it.
function sideLabel(session: AgentSession, entryCount: number, continued: boolean): string {
    let model = "?";
    let tools = READ_ONLY_TOOLS.join(",");
    try {
        model = session.model?.id ?? "?";
        const active = session.getActiveToolNames();
        if (active.length > 0) tools = active.join(",");
    } catch {
        // keep the fallbacks
    }
    return `btw · ${entryCount} entries · ${model} · ${tools} · ${continued ? "cont" : "new"}`;
}

async function createSide(ctx: ExtensionContext): Promise<Side> {
    const loader = new DefaultResourceLoader({
        cwd: ctx.cwd,
        agentDir: getAgentDir(),
        noExtensions: true,
        noContextFiles: true,
        noSkills: true,
        systemPromptOverride: () => SIDE_IDENTITY,
    });
    await loader.reload();

    const { session } = await createAgentSession({
        cwd: ctx.cwd,
        model: ctx.model,
        thinkingLevel: ctx.thinkingLevel,
        tools: READ_ONLY_TOOLS,
        sessionManager: seedManager(ctx),
        resourceLoader: loader,
    });

    const unsubscribe = session.subscribe((event) => {
        if (event.type === "message_update" && event.assistantMessageEvent.type === "text_delta") {
            panel.answer += event.assistantMessageEvent.delta;
            refreshPanel();
        }
    });

    side = { session, unsubscribe };
    return side;
}

async function startBtw(question: string, ctx: ExtensionCommandContext): Promise<void> {
    if (ctx.mode !== "tui") {
        ctx.ui.notify("btw needs interactive (tui) mode", "warning");
        return;
    }
    if (question === "") {
        ctx.ui.notify("usage: /btw <question>", "info");
        return;
    }
    if (answering) {
        ctx.ui.notify("btw is still answering the previous question", "warning");
        return;
    }

    answering = true;
    panel.question = question;
    panel.answer = "";
    panel.status = "thinking…";
    showPanel(ctx);
    refreshPanel();

    let current: Side | undefined;

    try {
        const continued = side !== undefined;
        current = side ?? (await createSide(ctx));
        panel.header = sideLabel(current.session, ctx.sessionManager.getEntries().length, continued);
        await current.session.prompt(continued ? question : SIDE_PREFIX + question, { expandPromptTemplates: false });
        panel.answer = current.session.getLastAssistantText() ?? panel.answer;
        panel.status = panel.answer.trim() === "" ? "(no text answer)" : "";
    } catch (error) {
        // `/btw-close` drops the handle on purpose: its abort is not a failure.
        const closedUnderUs = current !== undefined && side !== current;
        resetSide();
        panel.status = "";
        if (!closedUnderUs) {
            panel.answer = `[btw failed] ${describeError(error)}`;
            ctx.ui.notify(`btw: ${describeError(error)} - side session reset, /btw will start a new one`, "error");
        }
    } finally {
        answering = false;
        refreshPanel();
    }
}

export default function btw(pi: ExtensionAPI) {
    pi.registerCommand("btw", {
        description: "Ask a follow-up question with this session's context, off the transcript (usage: /btw <question>)",
        handler: async (args, ctx) => {
            void startBtw(args.trim(), ctx);
        },
    });

    pi.registerCommand("btw-close", {
        description: "Dispose the /btw side session and clear its panel",
        handler: async (_args, ctx) => {
            const hadSession = resetSide();
            hidePanel(ctx);
            ctx.ui.notify(hadSession ? "btw: side session closed" : "btw: nothing open", "info");
        },
    });

    // A switched or fresh session has different context, so a side session
    // seeded from the old one is stale; drop it rather than continue it.
    pi.on("session_start", (_event, ctx) => {
        resetSide();
        hidePanel(ctx);
    });

    pi.on("session_shutdown", () => {
        resetSide();
    });
}
