// The agent's settings, from the JSON file the Nix module writes (modules/features/pi-agent.nix). Nothing here is a
// secret: secrets come as file paths, read by the tools that need them.
import { readFileSync } from "node:fs";

export type ModelConfig = {
	readonly id: string;
	readonly name: string;
	readonly contextWindow: number;
	readonly maxTokens: number;
	readonly reasoning: boolean;
	readonly images: boolean;
};

export type McpServerConfig = {
	/** One line for the model: what the server is for. */
	readonly description: string;
	/** A program speaking MCP over stdio, or a Streamable HTTP endpoint. */
	readonly command?: string;
	readonly args?: readonly string[];
	readonly env?: Readonly<Record<string, string>>;
	readonly url?: string;
	/** Only these of its tools; absent: all. */
	readonly tools?: readonly string[];
	/** Offered to the model only after tool_search finds them, for servers with many tools. */
	readonly deferred?: boolean;
};

export type Config = {
	/** The conversations (SQLite), and tool output too long for the model. */
	readonly dataDir: string;
	/** Where its shell and file tools start: its home, later its Cosmos clone. */
	readonly workspace: string;
	/** The standing instructions (the agent's AGENTS.md). */
	readonly instructionsFile: string;
	readonly models: {
		/** llama-swap on nabu, OpenAI-compatible. */
		readonly baseUrl: string;
		readonly default: string;
		readonly thinkingLevel: "off" | "low" | "medium" | "high" | "xhigh";
		readonly list: readonly ModelConfig[];
	};
	/** The decision model, on every shell command. */
	readonly approval: { readonly url: string; readonly model: string; readonly timeoutMs: number };
	/** The Telegram bridge's socket for messages to the owner. */
	readonly telegram: string;
	/** Tool rounds one run may take before it stops and says so. */
	readonly maxTurns: number;
	readonly mcpServers: Readonly<Record<string, McpServerConfig>>;
};

export function loadConfig(path: string): Config {
	return JSON.parse(readFileSync(path, "utf8")) as Config;
}
