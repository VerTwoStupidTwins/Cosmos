import { obj, oneOf, opt, str } from "@earendil-works/pi-roam/v1";
import { defineTool } from "@earendil-works/pi-roam/v1/worker/harness";
import { requestCheck } from "./diagnostics.ts";

const dimensions = {square: [1024, 1024], landscape: [1152, 768], portrait: [768, 1152]};
const failure = (text: string) => ({isError: true, output: [{type: "text" as const, text}]});

export function imageTool(path: string) {
  return defineTool({
    name: "cosmos_image", direct: true, scope: "main", callers: ["model"],
    description: "Generate one local image with Klein 9B on both Nabu P100s. Use only for explicit image creation requests. Supply a visual description and optional format. The image is returned in this chat.",
    parameters: obj({prompt: str({max: 4096}), format: opt(oneOf("square", "portrait", "landscape"))}),
    execute: async ({prompt, format = "square"}, api, context) => {
      const signal = context.abortSignal;
      if (!prompt.trim() || Buffer.byteLength(prompt) > 4096) return failure("Provide a prompt of 1 to 4096 UTF-8 bytes.");
      try {
        signal?.throwIfAborted();
        api.output("Generating a " + format + " image on Nabu with Klein 9B…\n");
        const reply = JSON.parse(await requestCheck(path, {action: "image", host: "nabu", prompt, format}, signal));
        if (reply.status === "offline") return failure("Klein is offline. Ask the owner to start it on Nabu.");
        if (reply.status === "busy") return failure("Klein is already generating an image. Do not retry automatically.");
        if (reply.status !== "ok" || typeof reply.image !== "string") throw new Error();
        const bytes = Buffer.from(reply.image, "base64");
        const [width, height] = dimensions[format];
        if (bytes.toString("base64") !== reply.image || bytes.readBigUInt64BE() !== 0x89504e470d0a1a0an ||
            bytes.readUInt32BE(16) !== width || bytes.readUInt32BE(20) !== height) throw new Error();
        return {output: [{type: "image" as const, data: reply.image, mimeType: "image/png"}]};
      } catch (error) {
        if (signal?.aborted) throw error;
        return failure("No usable image returned. Do not retry automatically or use another provider.");
      }
    },
  });
}
