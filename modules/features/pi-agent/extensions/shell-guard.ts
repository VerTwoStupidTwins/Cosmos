// The decision model on every shell command the agent runs as pi on lugh (pi-agent.nix): APPROVE runs it, DENY
// blocks it, and anything else (ESCALATE, an odd answer, no answer) asks the owner when they are at the terminal and
// blocks it when nobody is. The same question, endpoint and threshold as the hosts tool's, through the approval adapter
// on nabu. No imports, so it loads with any pi.

const endpoint = process.env.PI_DECISION_URL ?? "http://nabu.netbird.cloud:8080/v1/chat/completions";

async function decide(command: string, cwd: string): Promise<string> {
	const content =
		`flagged as: a shell command the homelab agent wants to run on lugh as its own unprivileged user, in ${cwd}\n` +
		`<command>\n${command}\n</command>`;
	try {
		const response = await fetch(endpoint, {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({ model: "approval", messages: [{ role: "user", content }], max_tokens: 8, temperature: 0 }),
			signal: AbortSignal.timeout(60_000),
		});
		if (!response.ok) return "ESCALATE";
		const reply = await response.json();
		const word = String(reply?.choices?.[0]?.message?.content ?? "")
			.replace(/[^A-Za-z]/g, "")
			.toUpperCase();
		return ["APPROVE", "DENY", "ESCALATE"].includes(word) ? word : "ESCALATE";
	} catch {
		return "ESCALATE";
	}
}

export default function (pi: any) {
	pi.on("tool_call", async (event: any, ctx: any) => {
		if (event.toolName !== "bash") return;
		const command = String(event.input?.command ?? "");
		const verdict = await decide(command, ctx.cwd);
		if (verdict === "APPROVE") return;
		if (verdict === "DENY") return { block: true, reason: "The decision model denied this command." };
		if (ctx.hasUI && (await ctx.ui.confirm("The decision model asks you", `Run this as pi on lugh?\n\n${command}`))) {
			return;
		}
		return {
			block: true,
			reason: ctx.hasUI
				? "The owner refused this command."
				: "The decision model didn't approve this command and nobody is at the terminal to.",
		};
	});
}
