import {setTimeout as delay} from "node:timers/promises";
import { createConnection } from "node:net";
import { obj, oneOf } from "@earendil-works/pi-roam/v1";
import { defineTool } from "@earendil-works/pi-roam/v1/worker/harness";

export function requestCheck(path: string, request: object, signal?: AbortSignal): Promise<string> {
  return new Promise((resolve, reject) => {
    const socket = createConnection(signal ? {path, signal} : {path});
    const timer = setTimeout(() => socket.destroy(new Error("timeout")), 24000);
    let data = "";
    socket.setEncoding("utf8");
    socket.once("connect", () => socket.write(JSON.stringify(request) + "\n"));
    socket.on("data", chunk => {
      data += chunk;
      if (data.length > 8192) socket.destroy(new Error("oversize"));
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
    description: "Read-only Nabu diagnostics. failed lists failed units. overview waits up to five minutes " +
      "for owner approval via Telegram or on Lugh and continues automatically. Never retry a denial or expiry.",
    parameters: obj({check: oneOf("failed", "overview")}),
    execute: async ({check}, api, context) => {
      const signal = context.abortSignal;
      const request = {host: "nabu", action: check};
      try {
        signal?.throwIfAborted();
        const deadline = performance.now() + 300_000;
        let text = await requestCheck(path, request, signal);
        let result = JSON.parse(text);
        if (result.status === "pending") {
          const ticket = result.ticket;
          if (check !== "overview" || typeof ticket !== "string" || !/^[a-f0-9]{32}$/.test(ticket)) {
            throw new Error("invalid pending check");
          }
          api.output("Waiting for Telegram approval of Nabu overview " + ticket.slice(0, 8) + ".\n");
          // Keep a single tool call open. Only the broker can consume and dispatch an approved ticket.
          while (result.status === "pending") {
            if (result.ticket !== ticket) throw new Error("ticket changed");
            if (performance.now() >= deadline) {
              return {isError: true, output: [{type: "text", text: "Approval timed out. Do not retry."}]};
            }
            await delay(interval, undefined, signal ? {signal} : {});
            signal?.throwIfAborted();
            text = await requestCheck(path, {...request, ticket}, signal);
            result = JSON.parse(text);
          }
        }
        return {isError: result.status !== "ok", output: [{type: "text", text}]};
      } catch (error) {
        if (signal?.aborted) throw error;
        return {isError: true, output: [{type: "text", text: "Diagnostics unavailable. Do not retry through a shell."}]};
      }
    },
  });
}

export const diagnostics = diagnosticTool("/run/hermes-diagnostics.sock");
