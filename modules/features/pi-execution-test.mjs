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

// Only the first line of the real user's public request may reach the planner.
const {codingTool} = await import("./pi-hermes/coding.ts");
assert(extensions.some(e => e.tools?.some(t => t.name === "cosmos_code")));
async function coding(text, verdicts) {
  const calls = [], cloud = [];
  const turns = new Map([[1, {input:12, text, used:false}]]);
  const tool = codingTool(turns, async (model, instruction, data) => {
    calls.push(model);
    assert.equal(data.source, "PRIVATE source");
    return model === "nano" ? verdicts.shift() : "PRIVATE implementation";
  }, async (brief, retry) => {
    cloud.push([brief, retry]);
    return "design";
  });
  const run = () => tool.execute({context:"PRIVATE source"}, {conversationId:1}, ctx);
  const result = await run();
  assert.equal((await run()).isError, true);
  return {calls, cloud, result};
}
const publicTask = await coding("code public: Fix rounding\nPRIVATE local notes", ["REVISE","REVISE","PASS"]);
assert.deepEqual(publicTask.cloud, [["Fix rounding",false],["Fix rounding",true]]);
assert.deepEqual(publicTask.calls, ["engine404","nano","engine404","nano","engine404","nano"]);
assert.equal(publicTask.result.isError, false);
const privateTask = await coding("code: PRIVATE\ncode public: no", ["ESCALATE","REVISE"]);
assert.deepEqual(privateTask.cloud, []);
assert.deepEqual(privateTask.calls, ["engine404","engine404","nano","engine404","nano"]);
assert.equal(privateTask.result.isError, true);
assert(!privateTask.result.output[0].text.includes("PRIVATE implementation"));
for (const input of ["code public:\nPRIVATE", "profile: PRIVATE", "private: code public: test"]) {
  const blocked = await coding(input, []);
  assert.equal(blocked.result.isError, true);
  assert.deepEqual(blocked.cloud, []);
  assert.deepEqual(blocked.calls, []);
}

const {intakeTool} = await import("./pi-hermes/book.ts");
assert(extensions.some(e => e.tools?.some(t => t.name === "cosmos_ingest")));
for (const text of ["review proposals", "please run ingest --deep", "private: ingest inbox:/x.pdf"]) {
  const intake = intakeTool("fixture", new Map([[1, {input:1, text}]]));
  assert((await intake.execute({}, {conversationId:1}, ctx)).isError);
}
const grouped = bookTool(async (_, view, wiki) => view + " " + wiki);
assert.match((await grouped.execute({view:"proposals", wiki:"metrology"})).output[0].text, /proposals metrology/);
assert((await grouped.execute({view:"proposals", wiki:"../bad"})).isError);

{
  const {publicationTool} = await import("./pi-hermes/book.ts");
  const calls = [];
  const turns = new Map();
  const tool = publicationTool("session", turns, async request => { calls.push(request); return "ok"; });
  const publish = () => tool.execute({action:"publish",wiki:"demo"}, {conversationId:1});
  assert((await publish()).isError);
  turns.set(1, {input:1,text:"Approve other abcdef0123"});
  assert((await publish()).isError);
  assert.equal(calls.length, 0);
  turns.set(1, {input:2,text:"Approve demo abcdef0123"});
  await publish();
  assert.equal(calls[0].code,"abcdef0123");
  assert.deepEqual(calls[0].scope, ["session",1]);
}

{
  const {patchTool} = await import("./pi-hermes/repository.ts");
  const turns = new Map([[3,{input:1,text:"cosmos public: Update README\nLocal note",used:false}]]);
  const api = {conversationId:3};
  const events = [];
  const repo = async request => {
    events.push(request.action);
    if (request.action === "read") return {files:{"README.md":"Private"},base:"base"};
    if (request.action === "check") return {diff:"Verified diff", checks:["git"]};
    if (request.action === "save") assert.equal(request.diff,"Verified diff");
    return {receipt:"saved"};
  };
  const tool = codingTool(turns,async (model, instruction, data) => {
    if (model === "nano") {
      assert.equal(data.candidate,"Verified diff");
      return "PASS";
    }
    return JSON.stringify({edits:[{path:"README.md",old:"Private",new:"Example"}]});
  },async brief => { assert.equal(brief,"Update README"); return "Plan"; },repo,"fixture");
  const result = await tool.execute({files:"README.md"},api,ctx);
  assert.equal(result.isError,false);
  assert.deepEqual(events,["read","check","save"]);
  const patch = patchTool("fixture",turns,repo);
  assert((await patch.execute({},api,ctx)).isError);
  turns.set(3,{input:2,text:"Open PR 0123456789abcdef"});
  await patch.execute({id:"0123456789abcdef"},api,ctx);
  await patch.execute({},api,ctx);
  assert.deepEqual(events.slice(-2),["diff","publish"]);
}

{
  const requests = [];
  const inbox = bookTool(() => assert.fail("Listing should not read a report"), async request => {
    requests.push(request);
    return "Inbox 1/1\n3 unsubmitted";
  });
  assert.match((await inbox.execute({view:"inbox"})).output[0].text,/3 unsubmitted/);
  await inbox.execute({view:"inbox",folder:"05",page:2});
  assert((await inbox.execute({view:"inbox",id:bookId})).isError);
  assert((await inbox.execute({view:"inbox",wiki:"casting"})).isError);
  assert.deepEqual(requests,[{view:"inbox",folder:"",page:1},{view:"inbox",folder:"05",page:2}]);
}

// Browser actions are independent of the conversation tool and cannot choose
// an approval scope or pass an arbitrary command to the knowledge executable.
{
  const {knowledge} = await import("./pi-hermes/knowledge.ts");
  const calls = [];
  const preview = {code:"0123456789", books:["Example"], create:true, diff:"+ A draft"};
  const send = body => knowledge({
    headers:new Headers({"content-type":"application/json"}),json:async()=>body
  }, "fixture", async args => { calls.push(args); return '{"results":[]}'; },
  async input => {
    calls.push(input);
    if (input.action==="preview") return "Proposal missing\n"+JSON.stringify(preview)+"\n";
    if (input.code!==preview.code) throw Error("stale");
    return "Published";
  }, async input => {calls.push(input);return "Inbox 1/1";});
  for(const body of [{action:"rebuild"},{action:"pages",value:"../demo"},
    {action:"publish",value:"demo"},{action:"preview",value:"demo",scope:["chat",1]}])
    assert.equal((await send(body)).status,400);
  assert.equal(calls.length,0);
  await send({action:"search",value:"--local"});
  assert.deepEqual(calls.pop().slice(-2),["--","--local"]);
  await send({action:"inbox",value:"02"});
  assert.deepEqual(calls.pop(),{view:"inbox",folder:"02",page:1});
  const result=await send({action:"preview",value:"demo"});
  assert.deepEqual(result.value,{text:"Proposal missing",preview});
  assert.deepEqual(calls.pop().scope,["knowledge-app","fixture"]);
  assert.equal((await send({action:"publish",value:"demo",code:"9876543210"})).status,503);
  assert.equal((await send({action:"publish",value:"demo",code:preview.code})).value.text,"Published");
  assert.deepEqual(calls.pop(),{scope:["knowledge-app","fixture"],action:"publish",wiki:"demo",format:"app",code:preview.code});
}
