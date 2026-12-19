// The decision model on every shell command the agent runs as pi on lugh, as the pi CLI's shell guard does
// (extensions/shell-guard.ts): APPROVE runs it, DENY blocks it, and anything else (ESCALATE, an odd answer, no answer)
// blocks it too, since nobody sits at this agent's terminal: the model is told to ask the owner instead. The same
// question, endpoint and model as the hosts tool's, through the approval adapter on nabu.
import { defineExtension, hook, ToolTask } from "@earendil-works/pi-durable";
import type { Config } from "./config.ts";

type Verdict = "APPROVE" | "DENY" | "ESCALATE";

export async function decide(config: Config["approval"], command: string, cwd: string): Promise<Verdict> {
	const content =
		`flagged as: a shell command the homelab agent wants to run on lugh as its own unprivileged user, in ${cwd}\n` +
		`<command>\n${command}\n</command>`;
	try {
		const response = await fetch(config.url, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({
				model: config.model,
				messages: [{ role: "user", content }],
				max_tokens: 8,
				temperature: 0,
			}),
			signal: AbortSignal.timeout(config.timeoutMs),
		});
		if (!response.ok) return "ESCALATE";
		const reply = (await response.json()) as { choices?: { message?: { content?: string } }[] };
		const word = String(reply.choices?.[0]?.message?.content ?? "")
			.replace(/[^A-Za-z]/g, "")
			.toUpperCase();
		return word === "APPROVE" || word === "DENY" ? word : "ESCALATE";
	} catch {
		return "ESCALATE";
	}
}

export function guardExtension(config: Config, log: (message: string) => void) {
	return defineExtension({
		name: "shell-guard",
		hooks: [
			hook(ToolTask, {
				beforeTool: async (call, api, context) => {
					if (call.name !== "bash") return undefined;
					const command = String((call.arguments as { command?: unknown }).command ?? "");
					// A gate runs again after a restart: the first verdict stands for this call, and d1 is asked once.
					const verdict =
						(await api.memo<Verdict>("shell-guard.verdict", context)) ??
						(await api.memo<Verdict>(
							"shell-guard.verdict",
							await decide(config.approval, command, config.workspace),
							context,
						));
					log(`shell guard: ${verdict}: ${command.slice(0, 300)}`);
					if (verdict === "APPROVE") return undefined;
					if (verdict === "DENY") return { block: "The decision model denied this command." };
					return {
						block:
							"The decision model wants the owner to decide on this command, and they are not at a terminal. " +
							"Do it another way, or ask the owner in your answer (they can run it themselves).",
					};
				},
			}),
		],
	});
}
