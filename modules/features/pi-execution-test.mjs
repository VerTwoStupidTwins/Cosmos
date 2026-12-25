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
import {requestCheck} from "./pi-hermes/diagnostics.ts";
const directory = await mkdtemp(tmpdir() + "/diag-");
const path = directory + "/check.sock";
const listener = createServer(conn => {
  conn.once("data", chunk => {
    assert.deepEqual(JSON.parse(chunk), {host:"nabu", action:"failed"});
    conn.end('{"status":"ok","failed_count":0}\n');
  });
});
await new Promise(resolve => listener.listen(path, resolve));
try {
  const result = await requestCheck(path, {host:"nabu", action:"failed"});
  assert.equal(JSON.parse(result).failed_count, 0);
} finally {
  await new Promise(resolve => listener.close(resolve));
  await rmdir(directory);
}
