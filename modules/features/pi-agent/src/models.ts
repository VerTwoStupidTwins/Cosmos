// nabu's models through llama-swap, as one pi-ai provider. Main runs in Radiance and helper in llama.cpp; both speak
// OpenAI chat completions and return thinking as reasoning_content.
import { createModels, createProvider, type Model, type MutableModels } from "@earendil-works/pi-ai";
import { openAICompletionsApi } from "@earendil-works/pi-ai/api/openai-completions.lazy";
import type { Config } from "./config.ts";

export const PROVIDER = "nabu";

export function nabuModels(config: Config): Model<"openai-completions">[] {
	return config.models.list.map((m) => ({
		id: m.id,
		name: m.name,
		api: "openai-completions",
		provider: PROVIDER,
		baseUrl: config.models.baseUrl,
		reasoning: m.reasoning,
		input: m.images ? ["text", "image"] : ["text"],
		cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
		contextWindow: m.contextWindow,
		maxTokens: m.maxTokens,
		// Qwen's chat template takes reasoning_effort as off, low, high or xhigh only: "medium" or a number fails the
		// request (llama.cpp, 2026-12-06), so the levels between map onto those.
		thinkingLevelMap: { off: "off", minimal: "low", low: "low", medium: "high", high: "high", xhigh: "xhigh", max: "xhigh" },
		compat: {
			supportsReasoningEffort: m.reasoning,
			supportsDeveloperRole: false,
			supportsStore: false,
			maxTokensField: "max_tokens",
			// Qwen's template accepts a system message only first; a changed prompt section restates the prompt instead.
			supportsMidConvoSystemMessages: false,
		},
	}));
}

export function createNabuModels(config: Config): MutableModels {
	const models = createModels();
	models.setProvider(
		createProvider({
			id: PROVIDER,
			name: "nabu",
			baseUrl: config.models.baseUrl,
			// llama-swap on the mesh asks for no key, but the OpenAI client sends one and refuses to go without.
			auth: { apiKey: { name: "nabu", resolve: async () => ({ auth: { apiKey: "local" } }) } },
			models: nabuModels(config),
			api: openAICompletionsApi(),
		}),
	);
	return models;
}
