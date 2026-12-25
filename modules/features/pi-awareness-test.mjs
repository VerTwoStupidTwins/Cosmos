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
