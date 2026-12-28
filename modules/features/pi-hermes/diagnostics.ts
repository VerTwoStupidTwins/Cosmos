import { createHash } from "node:crypto";
import {setTimeout as delay} from "node:timers/promises";
import { createConnection } from "node:net";
import { obj, oneOf, opt, str } from "@earendil-works/pi-roam/v1";
import { defineTool } from "@earendil-works/pi-roam/v1/worker/harness";

export function requestCheck(path: string, request: object, signal?: AbortSignal): Promise<string> {
  return new Promise((resolve, reject) => {
    const socket = createConnection(signal ? {path, signal} : {path});
    const image = "action" in request && request.action === "image";
    const timer = setTimeout(() => socket.destroy(new Error("timeout")), image ? 215000 : "binding" in request ? 80000 : 24000);
    let data = "";
    socket.setEncoding("utf8");
    socket.once("connect", () => socket.write(JSON.stringify(request) + "\n"));
    socket.on("data", chunk => {
      data += chunk;
      if (data.length > (image ? 6 * 1024 * 1024 : 8192)) socket.destroy(new Error("oversize"));
    });
    socket.once("error", reject);
    socket.once("close", () => {
      clearTimeout(timer);
      if (data.endsWith("\n")) resolve(data.trim());
      else reject(new Error("incomplete response"));
    });
  });
}

export function diagnosticTool(path: string, interval = 2500) {
  return defineTool({
    name: "cosmos_host_check", direct: true, scope: "main", callers: ["model"],
    description: "Read-only diagnostics. Default host nabu. inventory returns declared hardware without contacting the host. Use health for automatic load, memory, disk and failure count. " +
      "failed lists failed units. status and logs require unit (example sshd.service). logs gives keyword counts only. " +
      "workloads samples visible CPU and RSS for one second and includes FFmpeg workers and known service labels. " +
      "gpu reports available engine activity, VRAM, power and temperatures. sensors reads hardware temperatures. Detailed overview waits up to five minutes " +
      "for owner approval via Telegram or on Lugh and continues automatically. Never retry a denial or expiry.",
    parameters: obj({check: oneOf("inventory", "workloads", "failed", "overview", "health", "status", "logs", "gpu", "sensors"),
      host: opt(oneOf("brigid", "kuebiko", "lugh", "macuil", "nabu", "nisaba", "odin", "tenjin")),
      unit: opt(str({max: 199}))}),
    execute: async ({check, host = "nabu", unit}, api, context) => {
      const signal = context.abortSignal;
      const request = {host, action: check, unit};
      return perform(path, request, interval, check === "overview" ? host + " overview" : "", api, signal);
    },
  });
}

export function serviceTool(path: string, callers: ReadonlyMap<number, string>, interval = 2500) {
  return defineTool({
    name: "cosmos_service", direct: true, scope: "main", callers: ["model"],
    description: "Only on explicit user request. Change one Nisaba media service once. Waits for Telegram owner approval and checks the result. Never retry or use a shell.",
    parameters: obj({host: oneOf("nisaba"), unit: oneOf("jellyfin.service", "sonarr.service", "seerr.service"),
      action: oneOf("start", "stop", "restart")}),
    execute: async ({host, unit, action}, api, context) => {
      const caller = callers.get(api.conversationId);
      if (!caller) return {isError: true, output: [{type: "text", text: "No human requester. Do not retry."}]};
      const binding = createHash("sha256").update(JSON.stringify([caller, api.taskId, api.callId])).digest("hex");
      return perform(path, {host, unit, action, binding}, interval, [host, action, unit].join(" "), api, context.abortSignal);
    },
  });
}

async function perform(path: string, request: object, interval: number, label: string,
    api: {output(text: string): void}, signal?: AbortSignal) {
  try {
    signal?.throwIfAborted();
    const deadline = performance.now() + 300_000;
    let text = await requestCheck(path, request, signal);
    let result = JSON.parse(text);
    if (result.status === "pending") {
      const ticket = result.ticket;
      if (!label || typeof ticket !== "string" || !/^[a-f0-9]{32}$/.test(ticket)) {
        throw new Error("invalid pending check");
      }
      api.output("Waiting for Telegram approval of " + label + " " + ticket.slice(0, 8) + ".\n");
      // Keep a single tool call open. Only the broker can consume and dispatch an approved ticket.
      while (result.status === "pending") {
        if (result.ticket !== ticket) throw new Error("ticket changed");
        if (performance.now() >= deadline) {
          return {isError: true, output: [{type: "text" as const, text: "Approval timed out. Do not retry."}]};
        }
        await delay(interval, undefined, signal ? {signal} : {});
        signal?.throwIfAborted();
        if (performance.now() >= deadline) throw new Error("approval expired");
        text = await requestCheck(path, {...request, ticket}, signal);
        result = JSON.parse(text);
      }
    }
    return {isError: result.status !== "ok", output: [{type: "text" as const, text}]};
  } catch (error) {
    if (signal?.aborted) throw error;
    const text = "binding" in request ? "Outcome unknown. Check status. Never repeat the action." :
      "Diagnostics unavailable. Do not retry through a shell.";
    return {isError: true, output: [{type: "text" as const, text}]};
  }
}

export const diagnostics = diagnosticTool("/run/hermes-diagnostics.sock");
