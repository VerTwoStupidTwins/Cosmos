import { randomBytes } from "node:crypto";
import { SIGN_IN_STORAGE } from "@earendil-works/pi-roam/v1";
import type { HttpResponse } from "@earendil-works/pi-roam/v1/server";

export const browserHosts = ["roam.gatica.one", "cosmos-hermes-test.eu1.netbird.services"];
export function externalOrigin(headers: Headers) {
  const host = headers.get("host");
  return host && browserHosts.includes(host) ? "https://" + host : undefined;
}
export const browserLabel = "NetBird browser";

// The displayed code identifies a request. Only the initiating tab holds
// the separate redemption secret. Restarts cancel pending approvals.
const pending = new Map<string, { secret: string; until: number; subject?: string }>();

function prune() {
  for (const [code, entry] of pending) if (Date.now() >= entry.until) pending.delete(code);
}

export function begin() {
  prune();
  if (pending.size >= 32) return;
  const code = randomBytes(5).toString("hex").toUpperCase();
  if (pending.has(code)) return;
  const secret = randomBytes(32).toString("hex");
  pending.set(code, { secret, until: Date.now() + 180000 });
  return { code, secret };
}

export function approve(code: string, subject: string) {
  prune();
  const entry = pending.get(code);
  if (!entry || entry.subject) return false;
  entry.subject = subject;
  return true;
}

export function redeem(code: string, secret: string) {
  prune();
  const entry = pending.get(code);
  if (!entry || entry.secret !== secret) return;
  if (!entry.subject) return null;
  pending.delete(code);
  return entry.subject;
}

export function browserPage(nonce: string, privateDevice: boolean): HttpResponse {
  return { kind: "html", headers: { "Cache-Control": "no-store" }, body: `<!doctype html>
<html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Hermes · Browser access</title>
<style nonce="${nonce}">
body{color-scheme:dark;background:#15191e;color:#eee;font:17px/1.55 system-ui;margin:12vh auto;padding:1rem;max-width:32rem}
input,button{font:inherit;padding:.6rem;border-radius:.4rem}button{background:#89d4ea;border:0;color:#12171b;cursor:pointer}
strong{display:block;font:2rem monospace;margin:1rem 0}
</style><main><h1>Hermes browser access</h1>
${privateDevice ? `<p>Only enter a code shown on your own browser at <b>${browserHosts.join(" or ")}</b>.
Approval grants full owner access, including files, history and tools. Never approve a code sent by someone else.</p>
<input aria-label="Browser code" autocomplete="off" maxlength="11" placeholder="Browser code">` :
`<p>On your private device, sign into Hermes and open <b>https://hermes.gatica.one/approve</b>.
Enter the code there within three minutes. Keep this tab open.</p><strong></strong>`}
<button>${privateDevice ? "Approve full access" : "Get browser code"}</button>
<p role="status"></p></main>
<script nonce="${nonce}">
const key = ${JSON.stringify(SIGN_IN_STORAGE)};
const button = document.querySelector("button");
const message = document.querySelector("[role=status]");
async function post(data, token) {
  const headers = {"Content-Type":"application/json"};
  if (token) headers.Authorization = "Bearer " + token;
  const result = await fetch(location.pathname, {method:"POST", headers, redirect:"error", body:JSON.stringify(data)});
  if (!result.ok) throw new Error();
  return result.json();
}
button.onclick = async () => {
  button.disabled = true;
  try {
    const input = document.querySelector("input");
    if (input) {
      await post({code:input.value.replace(/[- ]/g,"").toUpperCase()}, localStorage.getItem(key));
      message.textContent = "Approved. Return to the requesting browser.";
      return;
    }
    const ticket = await post({start:true});
    document.querySelector("strong").textContent = ticket.code.slice(0,5) + "-" + ticket.code.slice(5);
    message.textContent = "Waiting for approval…";
    for (let i=0; i<90; i++) {
      await new Promise(resolve => setTimeout(resolve,2000));
      const result = await post(ticket);
      if (!result.token) continue;
      localStorage.setItem(key,result.token);
      const next = new URLSearchParams(location.search).get("next");
      location.replace(next === "profile" || next === "whoami" ? "/" + next + "?resumed" : "/");
      return;
    }
    throw new Error();
  } catch {
    message.textContent = "Check your private Hermes sign-in and request a fresh code.";
    button.disabled = false;
  }
};
</script></html>` };
}
