// agent-kit-bootstrap: injects a short agent-kit bootstrap message at session
// start and after compaction, with a dedup guard.
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const EXTREMELY_IMPORTANT_MARKER = "<EXTREMELY_IMPORTANT>";
const BOOTSTRAP_MARKER = "agent-kit:bootstrap injection for pi";

let injectBootstrap = true;

export default function agentKitBootstrap(pi: ExtensionAPI) {
	pi.on("session_start", async () => {
		injectBootstrap = true;
	});

	pi.on("session_compact", async () => {
		injectBootstrap = true;
	});

	pi.on("agent_end", async () => {
		injectBootstrap = false;
	});

	pi.on("context", async (event) => {
		if (!injectBootstrap) return;
		if (event.messages.some(messageContainsBootstrap)) return;

		const bootstrapMessage = {
			role: "user" as const,
			content: [{ type: "text" as const, text: bootstrapContent() }],
			timestamp: Date.now(),
		};

		const insertAt = firstNonCompactionSummaryIndex(event.messages);
		return {
			messages: [
				...event.messages.slice(0, insertAt),
				bootstrapMessage,
				...event.messages.slice(insertAt),
			],
		};
	});
}

function bootstrapContent(): string {
	return `${EXTREMELY_IMPORTANT_MARKER}
${BOOTSTRAP_MARKER}

You are running with ak: a push-based crew tool, one primary agent and N mates,
with files under .ak/ as the record and a push as the doorbell.

If a .ak-crew marker sits at or above your working directory (or AK_CREW is set),
you are a crew: your brief is .ak/crew/<name>/brief.md, you work only in your own
worktree, and you do a turn then stop - do not poll, sleep-wait, or watch for work.
Messages arrive as .ak/crew/<name>/inbox/NNN.md; ack one by moving it to
inbox/handled/. Hand back with "ak done" (stdin heredoc). Otherwise you are the
primary: bind where reports go with "ak primary <target>", spawn with
"ak spawn <name> <brief-file>", follow up with "ak send", and read state with
"ak ls" / "ak read <name>". docs/ak.md in the ak checkout is the reference.

Do the work yourself by default. You are the primary, not a dispatcher: spawn a crew
only when the work is genuinely massive or needs several tracks running at once -
independent investigations, independent large changes, a long-running build/test loop
you want to keep working past, or a risky change that deserves its own worktree.
Everything else - a bug fix, a feature, a refactor, docs, a test fix, a short
investigation - you do directly.
When you do split, say so in one line and why, then bind a wake target and run
"ak spawn <name> <brief-file>".

The crew-delegation skill covers the escalation procedure; lavish covers interactive
planning and review artifacts.

</EXTREMELY_IMPORTANT>`;
}

function messageContainsBootstrap(message: unknown): boolean {
	const content = (message as { content?: unknown }).content;
	if (typeof content === "string") return content.includes(BOOTSTRAP_MARKER);
	if (!Array.isArray(content)) return false;
	return content.some((part) => {
		return (
			part &&
			typeof part === "object" &&
			(part as { type?: unknown }).type === "text" &&
			typeof (part as { text?: unknown }).text === "string" &&
			(part as { text: string }).text.includes(BOOTSTRAP_MARKER)
		);
	});
}

function firstNonCompactionSummaryIndex(messages: unknown[]): number {
	let index = 0;
	while ((messages[index] as { role?: unknown } | undefined)?.role === "compactionSummary") {
		index += 1;
	}
	return index;
}
