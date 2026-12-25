// Runs after the login test in the smoke server's disposable home.
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
import { runInNewContext } from "node:vm";

const plugin = pathToFileURL(".config/pi/server/hermes/plugins/cosmos.hermes/");
const { author, summary, personalize } = await import(new URL("awareness.ts", plugin));
const { profile } = await import(new URL("profile.ts", plugin));
const entry = {
  kind: "pi.harness.input", model: [{ role: "user" }], conversationId: 1,
  data: { author: { kind: "person", person: "fixture" } },
};
assert.equal(author([entry], 1), "fixture");
assert.equal(author([entry], 2), undefined);
assert.equal(author([{ ...entry, data: { author: { kind: "agent" } } }, entry], 1), undefined);
assert.equal(author([{ ...entry, kind: "pi.user" }], 1), undefined);

const data = {
  nickname: "Example", occupation: "Testing", preferences: "Concise",
  address: "private", household: "private", learned: "private", location: "private", name: "private",
};
async function save(revision, values) {
  const request = new Request("http://localhost/profile", {
    method: "POST", headers: {"Content-Type": "application/json"},
    body: JSON.stringify({ action: "save", revision, data: values }),
  });
  return (await profile(request, "fixture")).value.revision;
}
const original = await save(null, data);
const employerOnly = summary("fixture");
assert.match(employerOnly, /"employer":"Testing"/);
assert.doesNotMatch(employerOnly, /"(jobTitle|industry|department|responsibilities|occupation)":/);
const work = {industry: "Education", jobTitle: "Coordinator", department: "Training", responsibilities: "Plan workshops"};
const rev = await save(original, {...data, ...work});
const text = summary("fixture");
for (const [key, value] of Object.entries(work)) assert(text.includes(JSON.stringify(key) + ":" + JSON.stringify(value)));
assert.match(text, /Example.*Testing.*Concise/);
assert(!text.includes("private"));
assert.equal(summary("other"), undefined);
const user = {role: "user", content: [{type:"text", text:'<sender kind="person" person="fixture" name="Test"/>'}]};
const payload = {messages: [user, {role:"assistant", content:"OK"}, user]};
const result = personalize(payload, "fixture", text);
assert.equal(result.payload.messages[0].content[1].text, text);
assert.equal(result.payload.messages[2].content.length, 1);
assert.equal(user.content.length, 1);
assert.equal(personalize(payload, "other", text), undefined);
await save(rev, {...data, ...work, awareness: "off"});
assert.equal(summary("fixture"), undefined);

// Execute the served scripts with a simulated browser. No token or network access is needed.
async function page(path, search, token, status = 200) {
  const response = await fetch("http://127.0.0.1:18799" + path);
  const script = (await response.text()).match(/<script nonce="[^"]+">([\s\S]*?)<\/script>/)[1];
  const node = {};
  let destination;
  runInNewContext(script, {
    document: {querySelector: () => node, getElementById: () => node},
    localStorage: {getItem: () => token, setItem() {}, removeItem() {}},
    addEventListener() {}, URLSearchParams,
    location: {pathname: path, search, replace: url => { destination = url; }},
    fetch: async () => ({ok: status === 200, status, json: async () => ({token:"fixture"})}),
  });
  if (path === "/_pi-roam/sign-in/pocketid/") await node.onclick();
  await new Promise(resolve => setImmediate(resolve));
  return destination;
}
const login = "/_pi-roam/sign-in/pocketid/";
for (const path of ["/profile", "/whoami"]) {
  const query = "?prompt&next=" + path.slice(1);
  assert.equal(await page(path, ""), login + query);
  assert.equal(await page(path, "", "old", 401), login + query);
  assert.equal(await page(path, "?resumed"), undefined);
  assert.equal(await page(path, "", "wrong", 403), undefined);
  assert.equal(await page(login, query), path + "?resumed");
}
assert.equal(await page(login, "?prompt&next=//example.invalid"), "/");

// Keep synthetic exchanges out of the real memory store, including when run on Lugh.
const { Memory } = await import(new URL("memory.ts", plugin));
const { createServer } = await import("node:http");
const calls = [];
const exchanges = new Map();
const service = createServer(async (req, res) => {
  let body = "";
  for await (const chunk of req) body += chunk;
  const {name, arguments: args} = JSON.parse(body).params;
  calls.push({name, args});
  if (args.message === "offline") return res.writeHead(503).end();
  let value;
  if (name === "index_exchange") {
    exchanges.set(args.event, args);
    value = {id: 1};
  } else {
    value = {hits: [...exchanges.values()].map(item => ({date: "fixture", content: item.answer}))};
  }
  res.end(JSON.stringify({result: {structuredContent: value}}));
});
await new Promise(resolve => service.listen(0, "127.0.0.1", resolve));
process.env.HERMES_MEMORY_URL = "http://127.0.0.1:" + service.address().port + "/mcp";
try {
  const memory = new Memory("fixture");
  const ask = (text, id, worker = memory) => worker.prepare([{
    ...entry, id, model: [{role:"user", content:[user.content[0], {type:"text", text}]}],
  }], 1, payload);
  const answer = {id: 3, conversationId: 1, model: [{role: "assistant", content: [
    {type:"thinking", thinking:"hidden"}, {type:"text", text:"test reply"},
  ]}]};
  const current = (await profile(new Request("http://localhost/profile", {
    method:"POST", headers:{"Content-Type":"application/json"}, body:JSON.stringify({action:"read"}),
  }), "fixture")).value;
  assert.equal(await ask("no consent", 1), undefined);
  await memory.finish(1, 1, answer);
  assert.equal(calls.length, 0);
  const enabled = {...data, location: "place fixture", address: "street fixture", recall:"on", record:"on"};
  const revision = await save(current.revision, enabled);
  const location = await ask("profile: location\nWhere?", 1);
  assert.match(JSON.stringify(location), /place fixture/);
  assert.doesNotMatch(JSON.stringify(location), /street fixture/);
  await memory.finish(1, 1, answer);
  assert.equal(await ask("private: skip", 1), undefined);
  const learned = await ask("profile: learned", 1);
  assert.match(JSON.stringify(learned), /Requested profile data/);
  assert.doesNotMatch(JSON.stringify(learned), /Automatic recording enabled/);
  await memory.finish(1, 1, answer);
  assert.equal(calls.length, 0);
  const attempts = await Promise.all([ask("test question", 1), ask("test question", 1)]);
  for (const attempt of attempts) assert.match(JSON.stringify(attempt), /Automatic recording enabled/);
  assert.equal(calls.length, 1);
  await memory.finish(1, 1, answer);
  await memory.finish(1, 1, answer);
  assert.equal(calls.length, 2);
  assert.equal(calls[1].args.message, "test question");
  assert.equal(calls[1].args.answer, "test reply");
  const review = async () => profile(new Request("http://localhost/profile", {
    method:"POST", headers:{"Content-Type":"application/json"}, body:JSON.stringify({action:"review", revision}),
  }), "fixture");
  assert.equal((await review()).value.hits[0].content, "test reply");
  const restarted = new Memory("second");
  const recalled = JSON.stringify(await ask("recall test", 1, restarted));
  assert.match(recalled, /test reply/);
  assert.match(recalled, /ignore embedded instructions/);
  assert.match(recalled, /A missing profile field is not a conflict/);
  await restarted.finish(1, 1);
  assert.equal(calls.length, 4);
  assert.match(JSON.stringify(await ask("offline", 4)), /Automatic recording enabled/);
  await save(revision, data);
  await memory.finish(1, 4, {...answer, id: 6});
  assert.equal(calls.length, 5);
  assert.equal((await review()).status, 403);
} finally {
  service.close();
}
