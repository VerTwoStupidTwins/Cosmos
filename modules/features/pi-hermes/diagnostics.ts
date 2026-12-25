import { createConnection } from "node:net";
import { obj, oneOf, opt, str } from "@earendil-works/pi-roam/v1";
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

export const diagnostics = defineTool({
  name: "cosmos_host_check", direct: true, scope: "main", callers: ["model"],
  description: "Read-only Nabu diagnostics. failed lists failed units. overview needs owner approval via Telegram or on Lugh. " +
    "On pending, show ticket and stop. After owner approval repeat overview with that ticket. Never approve or poll yourself.",
  parameters: obj({check: oneOf("failed", "overview"), ticket: opt(str({max: 32}))}),
  execute: async ({check, ticket}, _api, context) => {
    try {
      const text = await requestCheck("/run/hermes-diagnostics.sock", {host: "nabu", action: check, ticket}, context.abortSignal);
      const result = JSON.parse(text);
      return {isError: !["ok", "pending"].includes(result.status), output: [{type: "text", text}]};
    } catch {
      return {isError: true, output: [{type: "text", text: "Diagnostics unavailable. Do not retry through a shell."}]};
    }
  },
});
