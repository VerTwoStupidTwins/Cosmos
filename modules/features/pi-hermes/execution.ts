import { hook, ToolTask } from "@earendil-works/pi-roam/v1/worker";

const contextTools = new Set([
  "pi__docs__tools__list", "pi__docs__tools__read",
  "pi__context__tools__search", "pi__context__tools__read",
]);

// The journal should never contain user-chosen MCP names, arguments, paths or results.
const native = new Set(["cosmos_patch", "cosmos_repo", "cosmos_code", "cosmos_ingest", "cosmos_book", "cosmos_publish", "cosmos_service", "cosmos_host_check", "codemode", "bash", "read", "write", "edit", "handoff"]);
const families = [
  "terminals", "ports", "tools", "things", "providers", "mcp", "secrets",
  "subagents", "sessions", "plugins", "model_tools", "context", "docs",
];

function label(name: string) {
  if (native.has(name) || contextTools.has(name)) return name;
  return families.find(f => name.startsWith("pi__" + f + "__")) ?? "other";
}

type Mode = "audit" | "context" | "chat";

export function executionPolicy(value: string | undefined, log = console.error) {
  const mode: Mode = value === "audit" || value === "context" ? value : "chat";
  const pending = new Map<number, {start: number; sequence: number}>();
  let sequence = 0;
  const guidance = mode === "chat" ? "Tool execution is disabled. Answer from conversation context only."
    : mode === "context" ? "Only use codemode for Pi documentation list/read and conversation history search/read. Other tools are blocked."
    : "Tool calls are audited. Existing Pi permissions still apply.";
  const guard = hook(ToolTask, {
    beforeTool(call, api) {
      const nested = call.parent !== undefined;
      // The dispatcher and each operation behind it must pass separate checks.
      const allowed = mode === "audit" || (mode === "context" &&
        (nested ? contextTools.has(call.name) : call.name === "codemode"));
      const event = {start: performance.now(), sequence: ++sequence};
      pending.set(api.taskId, event);
      log("cosmos.tool", JSON.stringify({
        mode, phase: "decision", sequence: event.sequence, tool: label(call.name), nested,
        decision: allowed ? "pass" : "block",
      }));
      if (!allowed) return {block: "Blocked by the Hermes " + mode + " policy. Do not retry through another tool."};
      return undefined;
    },
    afterTool(call, result, api) {
      const event = pending.get(api.taskId);
      pending.delete(api.taskId);
      const code = result.diagnostics?.find(d =>
        ["blocked", "aborted", "interrupted", "invalid_arguments", "tool_unavailable", "restart_limit", "abandoned"].includes(d.code ?? ""))?.code;
      log("cosmos.tool", JSON.stringify({
        mode, phase: "result", sequence: event?.sequence, tool: label(call.name), nested: call.parent !== undefined,
        outcome: code ?? (result.isError ? "error" : "ok"),
        ms: event ? Math.round(performance.now() - event.start) : undefined,
      }));
      return undefined;
    },
  });
  return {guard, guidance};
}
