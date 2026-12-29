import { obj, oneOf, opt, str } from "@earendil-works/pi-roam/v1";
import { defineTool } from "@earendil-works/pi-roam/v1/worker/harness";

const generators = {
  klein: "Klein 9B", animagine: "Animagine XL 4.0 Opt", zimage: "Z-Image Turbo",
  animagine31: "Animagine XL 3.1", noobai: "NoobAI XL 1.1",
  anima: "Anima Aesthetic v1.1", moss: "MOSS-Image SFT Q8", chroma: "Chroma1-HD Q6_K",
  realvis: "RealVisXL v5", pony: "Realism Pony v3", lustify: "Lustify v2",
  bigasp: "BigASP v2", "realistic-vision": "Realistic Vision v6 B1",
};
const small = {square: [512, 512], landscape: [768, 512], portrait: [512, 768]};
const dimensions = {square: [1024, 1024], landscape: [1152, 768], portrait: [768, 1152]};
const failure = (text: string) => ({isError: true, output: [{type: "text" as const, text}]});

export function imageTool(baseUrl: string | undefined, send = fetch) {
  return defineTool({
    name: "cosmos_image", direct: true, scope: "main", callers: ["model"],
    description: "Generate one local image on Nabu. Honor explicit model requests. Use anima for Anima Aesthetic, moss for MOSS-Image and chroma for Chroma1-HD. For anime use animagine (4.0), animagine31 (3.1) or noobai (NoobAI XL 1.1). Choose animagine by default for anime, realvis for photo portraits, zimage for Z-Image Turbo. Default klein. Use only for explicit image creation requests. Supply a visual description and optional format. The image is returned in this chat.",
    parameters: obj({
      model: opt(oneOf("klein", "animagine", "animagine31", "noobai", "anima", "moss", "chroma", "zimage", "realvis", "pony", "lustify", "bigasp", "realistic-vision")),
      prompt: str({max: 4096}), format: opt(oneOf("square", "portrait", "landscape"))}),
    execute: async ({prompt, model = "klein", format = "square"}, api, context) => {
      if (!Object.hasOwn(generators, model)) return failure("Unknown image model.");
      const sizes = model === "realistic-vision" ? small : dimensions;
      const signal = context.abortSignal;
      if (!prompt.trim() || Buffer.byteLength(prompt) > 4096) return failure("Provide a prompt of 1 to 4096 UTF-8 bytes.");
      try {
        signal?.throwIfAborted();
        api.output("Generating a " + format + " image on Nabu with " + generators[model] + "…\n");
        if (!baseUrl) throw new Error();
        const timeout = AbortSignal.timeout(495000);
        const response = await send(baseUrl + "/images/generations", {
          method: "POST", redirect: "error", headers: {"Content-Type": "application/json"},
          signal: signal ? AbortSignal.any([signal, timeout]) : timeout,
          body: JSON.stringify({model, prompt, size: sizes[format].join("x"), response_format: "b64_json"}),
        });
        if (response.status === 429) return failure("The model is already generating an image. Do not retry automatically.");
        if (!response.ok || !response.body) throw new Error();
        const parts: Uint8Array[] = [];
        let total = 0;
        for await (const part of response.body) {
          total += part.length;
          if (total > 6 * 1024 * 1024) throw new Error();
          parts.push(part);
        }
        const image = JSON.parse(Buffer.concat(parts).toString()).data[0].b64_json;
        if (typeof image !== "string") throw new Error();
        const bytes = Buffer.from(image, "base64");
        const [width, height] = sizes[format];
        if (bytes.toString("base64") !== image || bytes.readBigUInt64BE() !== 0x89504e470d0a1a0an ||
            bytes.readUInt32BE(16) !== width || bytes.readUInt32BE(20) !== height) throw new Error();
        return {output: [{type: "image" as const, data: image, mimeType: "image/png"}]};
      } catch (error) {
        if (signal?.aborted) throw error;
        return failure("No usable image returned. Do not retry automatically or use another provider.");
      }
    },
  });
}
