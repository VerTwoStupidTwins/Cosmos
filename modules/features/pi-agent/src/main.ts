// The homelab agent's always-on half (pi-agent.nix runs it as pi on lugh): a Pi Durable harness whose conversations,
// model turns and tool calls are stored before anything is shown, so a restart picks up where it stopped. The owner
// talks to it on Telegram, through the bridge: the Hermes topic is its root conversation, and each incident gets one
// of its own. Its tools are the pi CLI's: shell and files as pi (each shell command past the decision model), and the
// same MCP servers.
import { readFileSync } from "node:fs";
import { mkdir } from "node:fs/promises";
import { createServer, type Socket } from "node:net";
import { join } from "node:path";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import { createRegistry, defineExtension, Harness, section, type Conversation } from "@earendil-works/pi-durable";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { createToolSearchExtension } from "@earendil-works/pi-durable/tool-search";
import { createCodingTools } from "@earendil-works/pi-durable/tools";
import { loadConfig } from "./config.ts";
import { guardExtension } from "./guard.ts";
import { installMcpServers, McpServer } from "./mcp.ts";
import { createNabuModels, PROVIDER } from "./models.ts";
import { answersExtension, IncidentConversations, send, type Inbound } from "./telegram.ts";

const log = (message: string) => console.error(message);
const context = BACKGROUND_CONTEXT;

const configPath = process.argv[2];
if (configPath === undefined) throw new Error("usage: pi-agent <config.json>");
const config = loadConfig(configPath);
await mkdir(config.dataDir, { recursive: true });
const incidents = new IncidentConversations(join(config.dataDir, "incidents.json"));

const registry = createRegistry();
registry.install(createCodingTools());
registry.install(createToolSearchExtension());
registry.install(guardExtension(config, log));
registry.install(answersExtension(config.telegram, incidents, log));
registry.install(
	defineExtension({
		name: "instructions",
		// Read at each request, so a changed AGENTS.md applies without a restart.
		sections: [section("agents", () => readFileSync(config.instructionsFile, "utf8"), { tag: false })],
	}),
);
const servers = Object.entries(config.mcpServers).map(([name, server]) => new McpServer(name, server, log));
void installMcpServers(registry, servers, join(config.dataDir, "tool-output"), log);

const harness = await Harness.open(
	await openNodeSqliteStorage(join(config.dataDir, "conversations.sqlite")),
	{
		models: createNabuModels(config),
		registry,
		env: ({ cwd }) => new NodeExecutionEnv({ cwd: cwd ?? config.workspace }),
		settings: {
			retry: { maxRetries: 3 },
			// A run that failed (nabu down, a turn limit) shouldn't hold back the owner's next message.
			afterFailedRun: "continue",
			// Main's window is 131K; its summary keeps the recent work verbatim.
			compaction: { reserveTokens: 16384, keepRecentTokens: 24000 },
		},
		onReport: (report) => log(`report: ${report.kind}: ${String(report.error)}`),
	},
	context,
);

const agent = {
	model: { provider: PROVIDER, modelId: config.models.default },
	thinkingLevel: config.models.thinkingLevel,
	cwd: config.workspace,
	// Hermes once spent 80 minutes in a loop: a run stops after this many tool rounds and says so.
	maxTurns: config.maxTurns,
};
const root = await harness.root(context, { agent });
await root.configure(agent, context);
harness.resume();

/** The incident's conversation, made the first time the owner writes about it. */
async function incidentConversation(incident: number): Promise<{ conversation: Conversation; fresh: boolean }> {
	const known = await incidents.conversation(incident);
	const existing = known === undefined ? undefined : await harness.conversation(known as never, context);
	if (existing !== undefined) return { conversation: existing, fresh: false };
	const conversation = await harness.createConversation({ ownership: { kind: "ownerless" }, agent }, context);
	await incidents.remember(incident, String(conversation.id));
	return { conversation, fresh: true };
}

async function receive(message: Inbound): Promise<void> {
	let conversation = root;
	let content = message.text;
	if (message.incident !== undefined) {
		const found = await incidentConversation(message.incident);
		conversation = found.conversation;
		if (found.fresh) {
			content =
				`This conversation is about incident #${message.incident}: read it with get_incident first, and record ` +
				`your steps in it.\n\nThe owner, in its Telegram topic:\n${message.text}`;
		}
	}
	const submission = await conversation.submit(
		{
			type: "input",
			content,
			// Telegram may deliver a message twice; the same request is admitted once.
			...(message.message_id !== undefined ? { requestId: `telegram-${message.message_id}` } : {}),
			// A message while it works joins the work at the next step rather than waiting for the answer.
			whenBusy: "steer",
		},
		context,
	);
	void submission.wait(context).then(
		async (settled) => {
			if (settled.status === "unanswered" && settled.reason !== "aborted") {
				log(`unanswered: ${settled.reason}: ${JSON.stringify(settled.detail ?? null).slice(0, 2000)}`);
				await send(config.telegram, `(No answer: ${settled.reason}.)`, message.incident);
			}
		},
		(error: unknown) => log(`waiting for an answer: ${String(error)}`),
	);
}

// The bridge's messages: one JSON object per connection, on the socket systemd passes in (pi-agent.socket).
// allowHalfOpen: the bridge closes its side once it has written, and still reads the answer.
const inbox = createServer({ allowHalfOpen: true }, (socket: Socket) => {
	let raw = "";
	socket.on("error", (error) => log(`inbox: ${String(error)}`));
	socket.setEncoding("utf8");
	socket.on("data", (chunk) => {
		raw += chunk;
		if (raw.length > 256 * 1024) socket.destroy();
	});
	socket.on("end", () => {
		let message: Inbound;
		try {
			message = JSON.parse(raw) as Inbound;
			if (typeof message.text !== "string") throw new Error("no text");
		} catch (error) {
			socket.end(`${JSON.stringify({ ok: false, error: String(error) })}\n`);
			return;
		}
		receive(message).then(
			() => socket.end(`${JSON.stringify({ ok: true })}\n`),
			(error: unknown) => {
				log(`a message from the owner: ${String(error)}`);
				socket.end(`${JSON.stringify({ ok: false, error: String(error) })}\n`);
			},
		);
	});
});
if (process.env.LISTEN_FDS !== "1") throw new Error("expects its socket from systemd (LISTEN_FDS=1)");
inbox.listen({ fd: 3 });
log("started");

for (const signal of ["SIGTERM", "SIGINT"] as const) {
	process.once(signal, () => {
		log("stopping");
		inbox.close();
		void Promise.all(servers.map((s) => s.close()))
			.then(() => harness.close(context))
			.finally(() => process.exit(0));
	});
}
