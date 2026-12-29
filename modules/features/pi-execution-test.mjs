// Exercise real Durable dispatch against in-memory tools. No shell, model or MCP service is contacted.
import assert from "node:assert/strict";
import { BACKGROUND_CONTEXT as ctx } from "@earendil-works/chord/context";
import { createModels, fauxProvider, fauxAssistantMessage, fauxText, fauxToolCall } from "@earendil-works/pi-ai";
import { createRegistry, defineExtension, defineTool, Harness, MemoryStorage } from "@earendil-works/pi-durable";
import { obj, str } from "@earendil-works/pi-schema";
import { executionPolicy } from "./pi-hermes/execution.ts";

// Verify that the shipped worker actually installs the gate in its assistant extension.
import worker from "./pi-hermes/worker.ts";
const extensions = [];
process.env.HERMES_TOOL_MODE = "chat";
worker.setup({serve: (_, register) => register({}, {
  registry: () => ({value: {session:"fixture"}}),
  contribute: (_, list) => extensions.push(...list),
})});
const installed = extensions.flatMap(e => e.hooks).find(h => h.task === "pi.tool");
assert(installed?.handlers.beforeTool && installed.handlers.afterTool);

assert(!extensions.some(e => e.tools?.length));
process.env.HERMES_TOOL_MODE = "audit";
worker.setup({serve: (_, register) => register({}, {
  registry: () => ({value: {session:"fixture"}}),
  contribute: (_, list) => extensions.push(...list),
})});
const check = extensions.flatMap(e => e.tools ?? []).find(t => t.name === "cosmos_host_check");
assert.equal(check.scope, "main");
assert.deepEqual(check.callers, ["model"]);

async function exercise(mode, expected) {
  const events = [];
  const policy = executionPolicy(mode, (channel, line) => {
    assert.equal(channel, "cosmos.tool");
    assert(!line.includes("PRIVATE"));
    events.push(JSON.parse(line));
  });
  const models = createModels();
  const provider = fauxProvider();
  models.setProvider(provider.provider);
  const registry = createRegistry();
  const invoked = [];
  const names = [...queries, ...restricted];
  const args = {value: "PRIVATE_input"};
  const tools = ["codemode", ...names].map(name => defineTool({
    name, description: "Inert test double", parameters: obj({value: str()}),
    execute: async (_, api, context) => {
      invoked.push(name);
      if (name === "codemode") {
        for (const target of names) await api.executeTool(target, args, context);
      }
      return {output: [fauxText("PRIVATE_output")]};
    },
  }));
  registry.install(defineExtension({name:"fixture", hooks:[policy.guard], tools}));
  const harness = await Harness.open(new MemoryStorage(), {models, registry}, ctx);
  try {
    const root = await harness.root(ctx, {agent:{model:{provider:"faux", modelId:"faux-1"}}});
    provider.setResponses([
      fauxAssistantMessage([fauxToolCall("bash", args, {id:"PRIVATE_direct"})], {stopReason:"toolUse"}),
      fauxAssistantMessage([fauxToolCall("codemode", args, {id:"PRIVATE_dispatch"})], {stopReason:"toolUse"}),
      fauxAssistantMessage([fauxText("done")]),
    ]);
    const result = await (await root.submit({type:"input", content:"test"}, ctx)).wait(ctx);
    assert.equal(result.status, "done");
    assert.deepEqual(invoked, expected);
    const decisions = events.filter(e => e.phase === "decision");
    assert.equal(decisions.length, expected.includes("codemode") ? names.length + 2 : 2);
    assert.equal(decisions.filter(e => e.nested).length, decisions.length - 2);
    for (const d of decisions) {
      const end = events.find(e => e.phase === "result" && e.sequence === d.sequence);
      assert.equal(end?.outcome, d.decision === "block" ? "blocked" : "ok");
      assert(end.ms >= 0);
    }
  } finally {
    await harness.close(ctx);
  }
}

const queries = ["pi__docs__tools__read", "pi__docs__tools__list", "pi__context__tools__search", "pi__context__tools__read"];
const restricted = ["pi__terminals__tools__open", "pi__docs__tools__configure", "pi__docs__tools__read_extra",
  "pi__things__workspace__make", "pi__ports__forwards__open", "PRIVATE_alias", "bash", "edit", "write", "read"];
await exercise("audit", ["bash", "codemode", ...queries, ...restricted]);
await exercise("context", ["codemode", ...queries]);
await exercise("chat", []);
await exercise(undefined, []);
await exercise("typo", []);
console.log("Hermes tool decisions and redacted results passed for direct and nested calls.");

// Keep the production socket out of the fixture, even when run on Lugh.
import {createServer} from "node:net";
import {mkdtemp, rmdir} from "node:fs/promises";
import {tmpdir} from "node:os";
import {imageTool} from "./pi-hermes/image.ts";
import {diagnosticTool, serviceTool, requestCheck} from "./pi-hermes/diagnostics.ts";
const directory = await mkdtemp(tmpdir() + "/diag-");
const path = directory + "/check.sock";
const calls = [];
const replies = [{status:"ok", failed_count:0}];
const listener = createServer(conn => {
  conn.once("data", chunk => {
    calls.push(JSON.parse(chunk));
    conn.end(JSON.stringify(replies.shift() ?? {status:"unexpected"}) + "\n");
  });
});
await new Promise(resolve => listener.listen(path, resolve));
try {
  const result = await requestCheck(path, {host:"nabu", action:"failed"});
  assert.equal(JSON.parse(result).failed_count, 0);
  assert.deepEqual(calls.pop(), {host:"nabu", action:"failed"});
  replies.push({status:"ok", ActiveState:"active"});
  await diagnosticTool(path).execute({host:"odin", check:"status", unit:"sshd.service"}, {}, {});
  assert.deepEqual(calls.pop(), {host:"odin", action:"status", unit:"sshd.service"});
  replies.push({status:"ok", host:"nisaba", source:"flake_inventory", declared_hardware:"fixture GPU"});
  const declared = await diagnosticTool(path).execute({host:"nisaba", check:"inventory"}, {}, {});
  assert.equal(JSON.parse(declared.output[0].text).source, "flake_inventory");
  assert.deepEqual(calls.pop(), {host:"nisaba", action:"inventory"});
  replies.push({status:"ok", interval_ms:1001, selected_processes:[{process:"ffmpeg"}]});
  const sample = await diagnosticTool(path).execute({host:"nisaba", check:"workloads"}, {}, {});
  assert.equal(JSON.parse(sample.output[0].text).selected_processes[0].process, "ffmpeg");
  assert.deepEqual(calls.pop(), {host:"nisaba", action:"workloads"});

  const draw = imageTool("http://fixture/v1", async (url, options) => {
    assert.equal(url, "http://fixture/v1/images/generations");
    calls.push(JSON.parse(options.body));
    return replies.shift();
  });
  const input = {prompt:"blue lake"};
  const png = Buffer.alloc(200000);
  png.writeBigUInt64BE(0x89504e470d0a1a0an);
  png.writeUInt32BE(1024, 16);
  png.writeUInt32BE(1024, 20);
  const image = png.toString("base64");
  replies.push(Response.json({data:[{b64_json:image}]}));
  const made = await draw.execute(input, {output:()=>{}}, {});
  assert.deepEqual(made.output, [{type:"image", mimeType:"image/png", data:image}]);
  assert.deepEqual(calls.pop(), {model:"klein", ...input, size:"1024x1024", response_format:"b64_json"});
  for (const model of ["klein", "animagine", "animagine31", "noobai", "anima", "moss", "chroma", "zimage", "realvis", "pony", "lustify", "bigasp", "realistic-vision"]) {
    const width = model === "realistic-vision" ? 512 : 768;
    const height = model === "realistic-vision" ? 768 : 1152;
    png.writeUInt32BE(width, 16);
    png.writeUInt32BE(height, 20);
    replies.push(Response.json({data:[{b64_json:png.toString("base64")}]}));
    const portrait = await draw.execute({...input, format:"portrait", model}, {output:()=>{}}, {});
    assert.equal(portrait.output[0].type, "image");
    assert.deepEqual(calls.pop(), {model, ...input, size:width+"x"+height, response_format:"b64_json"});
  }
  assert((await draw.execute({...input, model:"main"}, {}, {})).isError);
  assert.equal(calls.length, 0);
  for (const reply of [429, 503, 200]) {
    replies.push(Response.json({data:[{b64_json:"invalid"}]}, {status:reply}));
    assert((await draw.execute(input, {output:()=>{}}, {})).isError);
    assert.equal(calls.splice(0).length, 1);
  }
  const tool = diagnosticTool(path, 5);
  const ticket = "a".repeat(32);
  const pending = {status:"pending", ticket, seconds:300};
  const service = serviceTool(path, new Map([[1,"fixture"]]), 5);
  const args = {host:"nisaba", action:"restart", unit:"sonarr.service"};
  const serviceApi = {conversationId:1, taskId:3, callId:"fixture", output:()=>{}};
  assert((await service.execute(args, {...serviceApi, conversationId:2}, {})).isError);
  replies.push(pending, {status:"unverified"});
  assert((await service.execute(args, serviceApi, {})).isError);
  const poll = calls.pop();
  assert.match(poll.binding, /^[a-f0-9]{64}$/);
  assert.deepEqual(poll, {...args, binding:poll.binding, ticket});
  assert.deepEqual(calls.pop(), {...args, binding:poll.binding});
  const start = {host:"nabu", action:"overview"};
  const resume = {...start, ticket};
  const models = createModels();
  const provider = fauxProvider();
  models.setProvider(provider.provider);
  const registry = createRegistry();
  registry.install(defineExtension({name:"approval", tools:[tool]}));
  const harness = await Harness.open(new MemoryStorage(), {models, registry}, ctx);
  try {
    const root = await harness.root(ctx, {agent:{model:{provider:"faux", modelId:"faux-1"}}});
    replies.push(pending, pending, {status:"ok", failed_count:0});
    provider.setResponses([
      fauxAssistantMessage([fauxToolCall("cosmos_host_check", {check:"overview"}, {id:"overview"})], {stopReason:"toolUse"}),
      fauxAssistantMessage([fauxText("done")]),
    ]);
    const turn = await (await root.submit({type:"input", content:"overview"}, ctx)).wait(ctx);
    assert.equal(turn.status, "done");
    assert.deepEqual(calls.splice(0), [start, resume, resume]);
  } finally {
    await harness.close(ctx);
  }
  const api = {output: text => assert(!text.includes(ticket))};
  replies.push(pending, {status:"denied"});
  const denied = await tool.execute({check:"overview"}, api, {});
  assert(denied.isError);
  assert.deepEqual(calls.splice(0), [start, resume]);
  const controller = new AbortController();
  replies.push(pending);
  await assert.rejects(tool.execute({check:"overview"}, {output: () => controller.abort()},
    {abortSignal:controller.signal}), {name:"AbortError"});
  assert.deepEqual(calls, [start]);
} finally {
  await new Promise(resolve => listener.close(resolve));
  await rmdir(directory);
}

const {bookTool} = await import("./pi-hermes/book.ts");
const bookId = "a".repeat(64) + "-hybrid";
assert(extensions.flatMap(e => e.tools ?? []).some(t => t.name === "cosmos_book"));
const book = bookTool(async id => id ? "x".repeat(8000) + "evidence" : bookId);
assert.match((await book.execute({})).output[0].text, /hybrid/);
assert.match((await book.execute({id: bookId, page: 2})).output[0].text, /evidence/);
assert((await book.execute({id: "../credential.json"})).isError);
