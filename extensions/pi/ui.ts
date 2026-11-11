/**
 * ui: recreates the "breadcrumb footer" look requested from a reference
 * screenshot (path > branch > model > thinking > context gauge, plus a
 * second usage/quota line).
 *
 * Custom footer (`/statusline [on|off]`) - ON by default. Purely cosmetic,
 * safe to leave on:
 *      line 1: cwd > branch (+ dirty marker) > model > thinking level >
 *              context-window gauge/percent/tokens. "Branch" is the git branch,
 *              except inside a jj repo (colocated or not): jj keeps git HEAD
 *              detached, so pi's branch provider says "detached" there. We read
 *              jj instead and show `bookmark@change` (or just `@change`).
 *      line 2: provider usage/quota gauges (e.g. "5h" / "Week" windows),
 *              best-effort - only appears once the provider actually sends
 *              rate-limit-style response headers we can parse (see
 *              `parseUsageWindows` below). Anthropic subscription accounts
 *              are the most likely source of this; most API-key providers
 *              won't send anything usable, in which case the line is simply
 *              omitted. Use `/statusline headers` to inspect what was
 *              captured, and `/statusline demo` to preview the line with
 *              fake numbers.
 */

import type { ExtensionAPI, ExtensionContext, Theme, ThemeColor } from "@earendil-works/pi-coding-agent";
import { truncateToWidth } from "@earendil-works/pi-tui";
import { existsSync } from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

// ---------------------------------------------------------------------------
// Small formatting helpers
// ---------------------------------------------------------------------------

function homeRelative(p: string): string {
    const home = os.homedir();
    if (p === home) return "~";
    if (p.startsWith(home + path.sep)) return `~${p.slice(home.length)}`;
    return p;
}

/** Nearest ancestor of `cwd` that is a jj repo (or workspace) root, if any. */
function findJjRoot(cwd: string): string | null {
    let dir = cwd;
    for (;;) {
        if (existsSync(path.join(dir, ".jj"))) return dir;
        const parent = path.dirname(dir);
        if (parent === dir) return null;
        dir = parent;
    }
}

// `bookmarks` is empty when @ carries none; `empty` is the working-copy
// commit's emptiness after the implicit snapshot the jj command performs.
const JJ_STATE_TEMPLATE = 'bookmarks ++ "\t" ++ change_id.short(8) ++ "\t" ++ if(empty, "clean", "dirty")';

function trimNum(v: number): string {
    return Number.isInteger(v) ? String(v) : v.toFixed(1);
}

function fmtTokens(n: number): string {
    if (n >= 1_000_000) return `${trimNum(n / 1_000_000)}M`;
    if (n >= 1_000) return `${trimNum(n / 1_000)}k`;
    return `${n}`;
}

function fmtDuration(ms: number): string {
    if (!Number.isFinite(ms) || ms <= 0) return "0m";
    const totalMin = Math.round(ms / 60_000);
    const h = Math.floor(totalMin / 60);
    const m = totalMin % 60;
    if (h > 0) return m > 0 ? `${h}h${m}m` : `${h}h`;
    return `${m}m`;
}

/** Render a horizontal gauge: filled portion in `filledColor`, rest dim. */
function gauge(percent: number | null, width: number, theme: Theme, filledColor: ThemeColor = "accent"): string {
    const w = Math.max(1, width);
    if (percent == null) return theme.fg("dim", "─".repeat(w));
    const clamped = Math.min(100, Math.max(0, percent));
    const filled = Math.round((clamped / 100) * w);
    const rest = w - filled;
    return theme.fg(filledColor, "─".repeat(filled)) + theme.fg("dim", "─".repeat(rest));
}

const THINKING_COLOR: Record<string, ThemeColor> = {
    minimal: "thinkingMinimal",
    low: "thinkingLow",
    medium: "thinkingMedium",
    high: "thinkingHigh",
    xhigh: "thinkingXhigh",
    max: "thinkingMax",
};

function providerLabel(providerId?: string): string {
    switch (providerId) {
        case "anthropic":
            return "Claude";
        case "openai":
            return "OpenAI";
        case "google":
        case "google-vertex":
        case "gemini":
            return "Gemini";
        default:
            return providerId ? providerId[0]!.toUpperCase() + providerId.slice(1) : "Usage";
    }
}

// ---------------------------------------------------------------------------
// Best-effort provider usage/quota window parsing from response headers
// ---------------------------------------------------------------------------

interface UsageWindow {
    label: string;
    percent: number | null;
    resetMs: number | null;
}

const SUFFIX_RE = /-(limit|remaining|reset|resets[-_]?at|reset[-_]?at|status|used|utilization|percentage|pct)$/i;

function computePercent(fields: Record<string, string>): number | null {
    const pctRaw = fields.utilization ?? fields.percentage ?? fields.pct;
    if (pctRaw !== undefined) {
        const v = Number.parseFloat(pctRaw);
        if (!Number.isNaN(v)) return v <= 1 ? v * 100 : v;
    }
    const limit = fields.limit !== undefined ? Number.parseFloat(fields.limit) : undefined;
    const remaining = fields.remaining !== undefined ? Number.parseFloat(fields.remaining) : undefined;
    if (limit && remaining !== undefined && !Number.isNaN(limit) && !Number.isNaN(remaining) && limit > 0) {
        return ((limit - remaining) / limit) * 100;
    }
    return null;
}

function computeResetMs(raw: string | undefined): number | null {
    if (!raw) return null;
    const num = Number(raw);
    if (!Number.isNaN(num)) {
        if (num > 1e12) return num - Date.now(); // epoch ms
        if (num > 1e9) return num * 1000 - Date.now(); // epoch seconds
        return num * 1000; // relative seconds remaining
    }
    const parsed = Date.parse(raw);
    if (!Number.isNaN(parsed)) return parsed - Date.now();
    return null;
}

function labelFromGroupKey(key: string): string {
    const k = key.toLowerCase();
    const hourMatch = k.match(/(\d+)\s*h(?:our)?/);
    if (hourMatch) return `${hourMatch[1]}h`;
    const dayMatch = k.match(/(\d+)\s*d(?:ay)?/);
    if (dayMatch) {
        const n = Number(dayMatch[1]);
        return n === 7 ? "Week" : `${n}d`;
    }
    if (k.includes("week")) return "Week";
    if (k.includes("session")) return "Session";
    if (k.includes("daily") || k.includes("day")) return "Day";
    if (k.includes("month")) return "Month";
    const parts = key.split(/[-_]/).filter(Boolean);
    return parts[parts.length - 1] || key;
}

/**
 * Group raw rate-limit-ish headers by their base key (stripping known
 * -limit/-remaining/-reset/... suffixes) and turn each group into a usage
 * window. Purely heuristic - adapt `labelFromGroupKey`/`computePercent` if
 * your provider uses a different shape once you've inspected it via
 * `/statusline headers`.
 */
function parseUsageWindows(headers: Record<string, string>): UsageWindow[] {
    const groups = new Map<string, Record<string, string>>();
    for (const [key, value] of Object.entries(headers)) {
        const m = key.match(SUFFIX_RE);
        if (!m) continue;
        const groupKey = key.slice(0, key.length - m[0].length);
        const field = m[1]!.toLowerCase().replace(/[-_]/g, "");
        if (!groups.has(groupKey)) groups.set(groupKey, {});
        groups.get(groupKey)![field] = value;
    }

    const windows: UsageWindow[] = [];
    for (const [groupKey, fields] of groups) {
        const percent = computePercent(fields);
        if (percent === null) continue;
        const resetMs = computeResetMs(fields.reset ?? fields.resetsat ?? fields.resetat);
        windows.push({ label: labelFromGroupKey(groupKey), percent, resetMs });
    }

    return windows.sort((a, b) => (a.resetMs ?? Number.POSITIVE_INFINITY) - (b.resetMs ?? Number.POSITIVE_INFINITY)).slice(0, 2);
}

// ---------------------------------------------------------------------------
// Extension
// ---------------------------------------------------------------------------

export default function statusUI(pi: ExtensionAPI) {
    let footerEnabled = true;
    let demoMode = false;

    // Latest ExtensionContext seen from any event. Extension contexts expose
    // live model/thinking-level/getContextUsage(), so capturing it once and
    // re-reading it later inside render() reflects current state (same
    // pattern as examples/extensions/custom-footer.ts).
    let latestCtx: ExtensionContext | undefined;
    let requestFooterRender: (() => void) | undefined;

    const rateLimitHeaders: Record<string, string> = {};
    let gitDirty = false;
    let jjRoot: string | null = null;
    let jjLabel: string | null = null;
    let jjDirty = false;

    const captureCtx = (ctx: ExtensionContext) => {
        latestCtx = ctx;
        requestFooterRender?.();
    };

    pi.on("session_start", (_event, ctx) => captureCtx(ctx));
    pi.on("model_select", (_event, ctx) => captureCtx(ctx));
    pi.on("thinking_level_select", (_event, ctx) => captureCtx(ctx));
    pi.on("turn_start", (_event, ctx) => captureCtx(ctx));
    pi.on("turn_end", (_event, ctx) => captureCtx(ctx));
    pi.on("message_end", (_event, ctx) => captureCtx(ctx));

    pi.on("after_provider_response", (event) => {
        for (const [key, value] of Object.entries(event.headers)) {
            if (/ratelimit/i.test(key)) rateLimitHeaders[key.toLowerCase()] = value;
        }
    });

    async function refreshGitDirty(cwd: string): Promise<boolean> {
        try {
            const result = await pi.exec("git", ["status", "--porcelain"], { cwd, timeout: 3000 });
            return result.code === 0 && result.stdout.trim().length > 0;
        } catch {
            return false;
        }
    }

    /** `main@ysoumsqu`, or `@ysoumsqu` when the working copy has no bookmark. */
    async function readJjState(root: string): Promise<{ label: string; dirty: boolean } | null> {
        try {
            const result = await pi.exec("jj", ["log", "--no-graph", "-r", "@", "-T", JJ_STATE_TEMPLATE], {
                cwd: root,
                timeout: 4000,
            });
            if (result.code !== 0) return null;
            const [rawBookmarks = "", changeId = "", dirtyFlag = ""] = result.stdout.trim().split("\t");
            const bookmarks = rawBookmarks.split(/\s+/).filter(Boolean);
            const label = bookmarks.length > 0 ? `${bookmarks.join(",")}@${changeId}` : `@${changeId}`;
            return { label, dirty: dirtyFlag === "dirty" };
        } catch {
            return null;
        }
    }

    function getUsageWindows(): UsageWindow[] {
        if (demoMode) {
            return [
                { label: "5h", percent: 0, resetMs: (4 * 60 + 54) * 60_000 },
                { label: "Week", percent: 25, resetMs: (8 * 60 + 34) * 60_000 },
            ];
        }
        return parseUsageWindows(rateLimitHeaders);
    }

    function setFooter(ctx: ExtensionContext) {
        if (!footerEnabled) {
            ctx.ui.setFooter(undefined);
            return;
        }
        ctx.ui.setFooter((tui, theme, footerData) => {
            requestFooterRender = () => tui.requestRender();

            // jj keeps git HEAD detached, so pi's branch provider reports
            // "detached" for every colocated jj repo (and for a plain jj repo
            // there is no git HEAD to read at all). In a jj repo, read jj's
            // own working-copy state instead and leave git as the fallback.
            const cwd = latestCtx?.cwd ?? ctx.cwd;
            const currentCwd = () => latestCtx?.cwd ?? cwd;
            jjRoot = findJjRoot(currentCwd());

            const refreshVcs = async () => {
                const root = findJjRoot(currentCwd());
                if (root) {
                    const state = await readJjState(root);
                    jjRoot = root;
                    if (state && (state.label !== jjLabel || state.dirty !== jjDirty)) {
                        jjLabel = state.label;
                        jjDirty = state.dirty;
                        tui.requestRender();
                    }
                    return;
                }
                if (jjRoot !== null) {
                    jjRoot = null;
                    jjLabel = null;
                    jjDirty = false;
                    tui.requestRender();
                }
                // No git repo either (pi reports no branch): nothing to poll.
                if (footerData.getGitBranch() === null) return;
                const dirty = await refreshGitDirty(currentCwd());
                if (dirty !== gitDirty) {
                    gitDirty = dirty;
                    tui.requestRender();
                }
            };

            const branchUnsub = footerData.onBranchChange(() => {
                tui.requestRender();
                void refreshVcs();
            });

            void refreshVcs();
            const vcsTimer = setInterval(() => void refreshVcs(), 5000);

            return {
                dispose() {
                    branchUnsub();
                    clearInterval(vcsTimer);
                    requestFooterRender = undefined;
                },
                invalidate() { },
                render(width: number): string[] {
                    const sep = theme.fg("dim", " > ");
                    // Inside a jj repo the git branch is always "detached", which
                    // says nothing; jj's bookmark/change is the real identity. If jj
                    // is unavailable, show no branch rather than a lie.
                    const branch = jjRoot ? jjLabel : footerData.getGitBranch();
                    const dirty = jjRoot ? jjDirty : gitDirty;

                    const line1Parts: string[] = [theme.fg("text", homeRelative(latestCtx?.cwd ?? cwd))];
                    if (branch) {
                        const dirtyMark = dirty ? theme.fg("warning", " *") : "";
                        line1Parts.push(theme.fg("accent", branch) + dirtyMark);
                    }
                    const c = latestCtx;
                    if (c?.model) {
                        const modelLabel = c.model.id.split("/").pop() ?? c.model.id;
                        line1Parts.push(theme.fg("text", modelLabel));
                    }
                    if (c?.thinkingLevel) {
                        const color = THINKING_COLOR[c.thinkingLevel] ?? "dim";
                        line1Parts.push(theme.fg(color, c.thinkingLevel));
                    }
                    const usage = c?.getContextUsage();
                    if (usage) {
                        const gaugeStr = gauge(usage.percent, 12, theme, "accent");
                        const pctStr = usage.percent != null ? theme.fg("text", `${Math.round(usage.percent)}%`) : theme.fg("dim", "?%");
                        const tokensStr =
                            usage.tokens != null
                                ? theme.fg("dim", `${fmtTokens(usage.tokens)}/${fmtTokens(usage.contextWindow)}`)
                                : theme.fg("dim", fmtTokens(usage.contextWindow));
                        line1Parts.push(`${theme.fg("dim", "ctx")} ${gaugeStr} ${pctStr} ${tokensStr}`);
                    }
                    const line1 = line1Parts.join(sep);

                    const windows = getUsageWindows();
                    const lines = [truncateToWidth(line1, width)];
                    if (windows.length > 0) {
                        const provider = providerLabel(c?.model?.provider);
                        const parts = windows.map((w) => {
                            const gaugeStr = gauge(w.percent, 12, theme, "accent");
                            const pctStr = w.percent != null ? theme.fg("text", `${Math.round(w.percent)}%`) : theme.fg("dim", "?%");
                            const resetStr = w.resetMs != null ? theme.fg("dim", fmtDuration(w.resetMs)) : "";
                            return `${theme.fg("dim", w.label)} ${gaugeStr} ${pctStr}${resetStr ? ` ${resetStr}` : ""}`;
                        });
                        const line2 = `${theme.fg("text", provider)}${sep}${parts.join(sep)}`;
                        lines.push(truncateToWidth(line2, width));
                    }

                    // A custom footer replaces pi's built-in footer component, and the
                    // built-in footer is the only thing that draws ctx.ui.setStatus()
                    // entries (footer-data-provider.d.ts: getExtensionStatuses()). So
                    // passing the factory here silently drops every status segment
                    // ("ak @imports on", ...) unless we render them ourselves.
                    //
                    // Mirrors pi's built-in footer (FooterComponent.render, which calls
                    // its local sanitizeStatusText): sorted by key, whitespace collapsed,
                    // joined with a single space because status entries are independent
                    // texts rather than breadcrumb parts like the lines above, and the raw
                    // line is truncated before styling so a narrow footer cannot cut an
                    // escape sequence.
                    const statuses = footerData.getExtensionStatuses();
                    if (statuses.size > 0) {
                        const statusLine = Array.from(statuses.entries())
                            .sort(([a], [b]) => a.localeCompare(b))
                            .map(([, text]) => text.replace(/[\r\n\t]/g, " ").replace(/ +/g, " ").trim())
                            .join(" ");
                        lines.push(truncateToWidth(statusLine, width, theme.fg("dim", "...")));
                    }

                    return lines;
                },
            };
        });
    }

    pi.on("session_start", (_event, ctx) => setFooter(ctx));

    pi.registerCommand("statusline", {
        description: "Toggle the breadcrumb/usage footer, or inspect captured rate-limit headers (usage: /statusline [on|off|demo|headers])",
        handler: async (args, ctx) => {
            const arg = args.trim().toLowerCase();
            if (arg === "on") footerEnabled = true;
            else if (arg === "off") footerEnabled = false;
            else if (arg === "demo") {
                demoMode = !demoMode;
                ctx.ui.notify(`Statusline demo usage data ${demoMode ? "enabled" : "disabled"}`, "info");
                setFooter(ctx);
                return;
            } else if (arg === "headers") {
                const keys = Object.keys(rateLimitHeaders);
                ctx.ui.notify(
                    keys.length > 0
                        ? `Captured rate-limit headers: ${JSON.stringify(rateLimitHeaders)}`
                        : "No rate-limit-style response headers captured yet from this provider.",
                    "info",
                );
                return;
            } else footerEnabled = !footerEnabled;

            setFooter(ctx);
            ctx.ui.notify(`Statusline footer ${footerEnabled ? "enabled" : "disabled"}`, "info");
        },
    });
}
