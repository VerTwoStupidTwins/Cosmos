// The agent's side of Telegram. The bridge (agent-tools/telegram, its own user) holds the bot; the agent only writes to
// the bridge's socket, and reads the owner's messages from its own, which the bridge writes to.
//
// Conversations: the Hermes topic is the root conversation; each incident the owner writes about gets one of its own,
// kept in a small map file, so an incident's work and talk stay together and survive restarts. Every final answer is
// posted to the topic of the conversation it belongs to.
import { createConnection } from "node:net";
import { readFile, rename, writeFile } from "node:fs/promises";
import type { AssistantMessage } from "@earendil-works/pi-ai";
import { defineExtension, GenerationTask, hook } from "@earendil-works/pi-durable";

/** What the bridge sends: the owner's text, and the incident when written in its topic. */
export type Inbound = { readonly text: string; readonly incident?: number; readonly message_id?: number };

/** One message to the owner, in an incident's topic or in Hermes. */
export function send(socket: string, text: string, incident?: number): Promise<void> {
	return new Promise((resolve, reject) => {
		const connection = createConnection(socket);
		let reply = "";
		connection.setEncoding("utf8");
		connection.setTimeout(60_000, () => connection.destroy(new Error("the Telegram bridge didn't answer")));
		connection.on("connect", () => connection.end(JSON.stringify(incident === undefined ? { text } : { text, incident })));
		connection.on("data", (chunk) => (reply += chunk));
		connection.on("error", reject);
		connection.on("close", () => {
			try {
				const result = JSON.parse(reply) as { ok?: boolean; error?: string };
				if (result.ok === true) resolve();
				else reject(new Error(result.error ?? "the Telegram bridge refused the message"));
			} catch {
				reject(new Error("the Telegram bridge gave no answer"));
			}
		});
	});
}

/** Incident number to conversation, in a file beside the conversations. */
export class IncidentConversations {
	#map: Record<string, string> | undefined;

	constructor(private readonly path: string) {}

	async #load(): Promise<Record<string, string>> {
		if (this.#map === undefined) {
			try {
				this.#map = JSON.parse(await readFile(this.path, "utf8")) as Record<string, string>;
			} catch {
				this.#map = {};
			}
		}
		return this.#map;
	}

	async conversation(incident: number): Promise<string | undefined> {
		return (await this.#load())[String(incident)];
	}

	async incident(conversation: string): Promise<number | undefined> {
		const found = Object.entries(await this.#load()).find(([, id]) => id === conversation);
		return found === undefined ? undefined : Number(found[0]);
	}

	async remember(incident: number, conversation: string): Promise<void> {
		const map = await this.#load();
		map[String(incident)] = conversation;
		await writeFile(`${this.path}.tmp`, JSON.stringify(map));
		await rename(`${this.path}.tmp`, this.path);
	}
}

/** The answer's text, without its thinking. */
export function answerText(answer: AssistantMessage): string {
	return answer.content
		.flatMap((part) => (part.type === "text" ? [part.text] : []))
		.join("\n")
		.trim();
}

/** Every final answer, posted where the conversation belongs. */
export function answersExtension(
	socket: string,
	incidents: IncidentConversations,
	log: (message: string) => void,
	/** Each answer's text, for storing the exchange in memory. */
	onAnswer: (conversation: string, text: string) => void,
) {
	return defineExtension({
		name: "telegram-answers",
		hooks: [
			hook(GenerationTask, {
				onYield: async (answer, api, context) => {
					const text = answerText(answer);
					if (text === "") return undefined;
					onAnswer(String(api.conversationId), text);
					// The hook can run again after a restart: post each answer once.
					const key = `telegram.posted.${answer.responseId ?? answer.timestamp}`;
					if ((await api.memo<boolean>(key, context)) === true) return undefined;
					await api.memo(key, true, context);
					const incident = await incidents.incident(String(api.conversationId));
					await send(socket, text, incident).catch((error: unknown) =>
						log(`couldn't post an answer to Telegram: ${String(error)}`),
					);
					return undefined;
				},
			}),
		],
	});
}
