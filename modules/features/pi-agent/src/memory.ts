// Memory without being asked, through the memory service (agent-tools/memory) that Hermes uses, the way its memory
// plugin does (hermes/memory-plugin): the core items in the prompt, memories that match each owner message attached to
// it, and each answered exchange stored. The service turns a conversation's exchanges into lasting items on its own
// once it has been quiet for half an hour. The model keeps the recall, remember and update tools for the rest.
import type { McpServer } from "./mcp.ts";

/** The service's tools the model gets; the rest are for this code. */
export const MODEL_TOOLS = ["recall", "get", "list", "remember", "update", "retract", "stale_threads", "changes", "undo_change"];

// Auto-recall takes the service 1-3 s; past this the message goes without.
const RECALL_TIMEOUT_MS = 8_000;
// Taken again this often: a changed prompt costs the model's cache once, so not at every message.
const CORE_REFRESH_MS = 6 * 60 * 60 * 1000;

type Hit = { type?: string; id?: number; kind?: string; status?: string; date?: string; content?: string };

function label(hit: Hit): string {
	if (hit.type === "item") {
		const status = hit.status ? `, ${hit.status.replace(/_/g, " ")}` : "";
		return `#${hit.id} ${hit.kind ?? "item"}${status}`;
	}
	return hit.type === "topic" ? "past session" : "past conversation";
}

export function memoriesBlock(hits: readonly Hit[]): string {
	const lines = hits.map((h) => `- ${label(h)} (${h.date ?? ""}): ${h.content ?? ""}`).join("\n");
	return `<memories>\n${lines}\n</memories>`;
}

export class Memory {
	#core = "";
	#coreAt = 0;
	/** Each room's previous owner message, which short follow-ups are searched with. */
	#previous = new Map<string, string>();

	constructor(
		private readonly server: McpServer,
		private readonly log: (message: string) => void,
	) {}

	async #call(tool: string, args: Record<string, unknown>, timeoutMs?: number): Promise<Record<string, unknown>> {
		const client = await this.server.client();
		const signal = timeoutMs === undefined ? undefined : AbortSignal.timeout(timeoutMs);
		const result = await client.callTool(tool, args, signal === undefined ? {} : { signal });
		const value =
			(result.structuredContent as Record<string, unknown> | undefined) ??
			JSON.parse(
				(result.content ?? [])
					.flatMap((part) => (part.type === "text" ? [part.text] : []))
					.join("") || "{}",
			);
		if (result.isError === true || (typeof value.error === "string" && Object.keys(value).length <= 2)) {
			throw new Error(String(value.error ?? "the memory service failed"));
		}
		return value as Record<string, unknown>;
	}

	/** How memory works and the core items, for the prompt; refreshed in the background. */
	core(): string {
		if (Date.now() - this.#coreAt > CORE_REFRESH_MS) {
			this.#coreAt = Date.now();
			void this.#call("core_block", {}, RECALL_TIMEOUT_MS).then(
				(value) => {
					this.#core = String(value.text ?? "");
				},
				(error: unknown) => {
					// Tried again in a minute rather than in six hours.
					this.#coreAt = Date.now() - CORE_REFRESH_MS + 60_000;
					this.log(`memory: no core block: ${String(error)}`);
				},
			);
		}
		return this.#core;
	}

	/** Memories that match the owner's message, as a block to put before it, or "". */
	async recall(room: string, message: string): Promise<string> {
		const args: Record<string, unknown> = { message, room };
		const previous = this.#previous.get(room);
		if (previous !== undefined) args.previous = previous;
		try {
			const value = await this.#call("auto_recall", args, RECALL_TIMEOUT_MS);
			const hits = (value.hits as Hit[] | undefined) ?? [];
			return hits.length === 0 ? "" : memoriesBlock(hits);
		} catch (error) {
			this.log(`memory: auto-recall failed: ${String(error)}`);
			return "";
		}
	}

	/** One answered exchange, stored once per event. */
	async store(room: string, event: string, message: string, answer: string, tags: readonly string[]): Promise<void> {
		const args: Record<string, unknown> = { room, event, message, answer, tags };
		const previous = this.#previous.get(room);
		if (previous !== undefined) args.previous = previous;
		this.#previous.set(room, message);
		try {
			await this.#call("index_exchange", args);
		} catch (error) {
			this.log(`memory: storing an exchange failed: ${String(error)}`);
		}
	}
}
