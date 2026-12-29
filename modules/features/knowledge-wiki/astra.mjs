// Only the reader account can access Pi's subscription credential. Calls have no
// conversation history, filesystem tools, memory endpoint or fallback API key.
import {readFileSync, renameSync, writeFileSync, existsSync} from "node:fs";
import {randomUUID} from "node:crypto";
import {createModels} from "@earendil-works/pi-ai";
import {openaiProvider} from "@earendil-works/pi-ai/providers/openai";
import {registerLazyOAuthFlows} from "@earendil-works/pi-ai/lazy-oauth";

registerLazyOAuthFlows();
const provider = openaiProvider();
const oauth = provider.auth.oauth;
const models = createModels();
models.setProvider(provider);
const model = models.getModel("openai", "gpt-6.3-astra");
const signal = AbortSignal.timeout(10 * 60 * 1000);
process.umask(0o077);

function save(credential) {
  writeFileSync("credential.tmp", JSON.stringify(credential));
  renameSync("credential.tmp", "credential.json");
}

async function login() {
  if (!process.stdout.isTTY) throw Error("interactive terminal required");
  if (!existsSync("device")) writeFileSync("device", randomUUID(), {flag:"wx"});
  const device = readFileSync("device", "utf8").trim();
  const credential = await oauth.login({
    signal,
    notify(event) {
      if (event.type === "auth_url") console.log("Open this URL in your browser:\n" + event.url);
    },
    // Only the loopback callback forwarded over SSH can complete the sign-in.
    prompt() { return new Promise(() => {}); },
  }, {getDeviceId: () => device, agentName: "Hermes book reader"});
  save(credential);
  console.log("ChatGPT connected. Model access is checked on the first analysis.");
}

async function analyze() {
  let credential = JSON.parse(readFileSync("credential.json", "utf8"));
  if (credential.expires <= Date.now()) {
    credential = await oauth.refresh(credential, signal);
    save(credential);
  }
  const {prompt, images} = JSON.parse(readFileSync(0, "utf8"));
  const content = [{type:"text", text:prompt}];
  for (const image of images) {
    content.push({type:"text", text:image.label}, {type:"image", mimeType:"image/png", data:image.data});
  }
  const answer = await models.completeSimple(model, {
    messages: [{role:"user", content, timestamp:Date.now()}],
  }, {...await oauth.toAuth(credential), signal, reasoning:"high", maxRetries:0});
  const text = answer.content.filter(c => c.type === "text").map(c => c.text).join("\n").trim();
  if (answer.stopReason !== "stop" || !text) throw Error("unfinished");
  process.stdout.write(text);
}

try {
  if (process.argv[2] === "login") await login();
  else await analyze();
} catch {
  // Upstream error bodies can contain access details or source material.
  console.error("ChatGPT request failed. Check the login, model access and usage limits.");
  process.exitCode = 1;
}
