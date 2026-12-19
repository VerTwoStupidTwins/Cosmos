// MCP servers as Pi Durable extensions: one extension (and code-mode namespace) per server, its tools named
// mcp__<server>__<tool> as Pi's coding agent names them. A server connects in the background; until it has, its
// namespace is pending, so a call that arrives early waits for it rather than failing. A server that dies is started
// again at the next call.
import { mkdir, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { randomUUID } from "node:crypto";
import type { Context } from "@earendil-works/chord/context";
import { defineExtension, defineTool, type Extension, type Registry } from "@earendil-works/pi-durable";
import {
	createMcpToolName,
	limitMcpContent,
	McpClient,
	mcpNamespace,
	normalizeMcpInputSchema,
	StdioTransport,
	StreamableHttpTransport,
	toMcpModelContent,
	type McpOutputSaver,
} from "@earendil-works/pi-mcp";
import type { McpServerConfig } from "./config.ts";

type McpTool = Awaited<ReturnType<McpClient["listTools"]>>[number];

/** Where full results too long for the model go, for it to read with its read tool. */
function outputSaver(dir: string): McpOutputSaver {
	return async (data, extension) => {
		await mkdir(dir, { recursive: true });
		const path = join(dir, `${randomUUID()}${extension}`);
		await writeFile(path, data);
		return path;
	};
}

export class McpServer {
	#client: McpClient | undefined;
	#connecting: Promise<McpClient> | undefined;

	constructor(
		readonly name: string,
		readonly config: McpServerConfig,
		private readonly log: (message: string) => void,
	) {}

	get namespace(): string {
		return mcpNamespace(this.name);
	}

	/** The connected client, connecting (again) when there is none. */
	client(): Promise<McpClient> {
		if (this.#client !== undefined) return Promise.resolve(this.#client);
		this.#connecting ??= this.#connect().finally(() => {
			this.#connecting = undefined;
		});
		return this.#connecting;
	}

	async #connect(): Promise<McpClient> {
		// A root command waits up to 6 minutes for its host, and approval up to 10 for the owner.
		const client = new McpClient({ name: "cosmos-pi-agent", version: "0.1.0", requestTimeoutMs: 700_000 });
		const transport =
			this.config.url !== undefined
				? new StreamableHttpTransport({ url: this.config.url, openGetStream: false })
				: new StdioTransport({
						command: this.config.command!,
						args: this.config.args ?? [],
						env: { ...(this.config.env ?? {}) },
						inheritEnv: true,
						stderr: "pipe",
						onStderr: (chunk) => this.log(chunk.trimEnd()),
					});
		client.onClose(() => {
			if (this.#client === client) this.#client = undefined;
		});
		await client.connect(transport);
		this.#client = client;
		return client;
	}

	async listTools(): Promise<McpTool[]> {
		const tools = await (await this.client()).listTools();
		const only = this.config.tools;
		return only === undefined ? tools : tools.filter((t) => only.includes(t.name));
	}

	async close(): Promise<void> {
		await this.#client?.close();
	}
}

/** The extension a server's tools come in; `tools` empty and `pending` while it connects. */
export function serverExtension(
	server: McpServer,
	tools: readonly McpTool[] | undefined,
	outputDir: string,
): Extension {
	const save = outputSaver(outputDir);
	const taken = new Set<string>();
	return defineExtension({
		name: `mcp-${server.name}`,
		namespace: {
			name: server.namespace,
			description: server.config.description,
			...(tools === undefined ? { pending: true } : {}),
		},
		tools: (tools ?? []).map((tool) => {
			const name = createMcpToolName(server.name, tool.name, (n) => taken.has(n));
			taken.add(name);
			return defineTool({
				name,
				description: tool.description ?? tool.title ?? tool.name,
				parameters: normalizeMcpInputSchema(tool.inputSchema as Record<string, unknown>),
				...(server.config.deferred === true ? { deferred: true as const } : {}),
				execute: async (args, _api, context: Context) => {
					const client = await server.client();
					const result = await client.callTool(tool.name, args as Record<string, unknown>, {
						...(context.abortSignal !== undefined ? { signal: context.abortSignal } : {}),
					});
					const content = await toMcpModelContent(server.name, result, { saveOutput: save });
					const limited = await limitMcpContent(content, save);
					return { output: limited.content, isError: result.isError === true };
				},
			});
		}),
	});
}

/**
 * Install every server's extension as pending, then connect them all in the background, each replacing its pending
 * extension with its tools once listed (or dropping `pending` if it fails, so early calls fail rather than wait).
 */
export function installMcpServers(
	registry: Registry,
	servers: readonly McpServer[],
	outputDir: string,
	log: (message: string) => void,
): Promise<void> {
	for (const server of servers) registry.install(serverExtension(server, undefined, outputDir));
	return Promise.all(
		servers.map(async (server) => {
			try {
				const tools = await server.listTools();
				registry.install(serverExtension(server, tools, outputDir));
				log(`mcp ${server.name}: ${tools.length} tools`);
			} catch (error) {
				registry.install(serverExtension(server, [], outputDir));
				log(`mcp ${server.name}: not connected: ${String(error)}`);
			}
		}),
	).then(() => undefined);
}
