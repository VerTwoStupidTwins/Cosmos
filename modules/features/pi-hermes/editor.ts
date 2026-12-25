import { resumeScript } from "./resume.ts";
import { SIGN_IN_STORAGE } from "@earendil-works/pi-roam/v1";
import type { HttpRoute } from "@earendil-works/pi-roam/v1/server";
import { fields } from "./profile.ts";

export const editor: HttpRoute = async (request) => ({
  kind: "html", headers: { "Cache-Control": "no-store" },
  body: `<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<link rel="stylesheet" href="/profile.css"><meta name="color-scheme" content="light dark"><title>My profile · Hermes</title>
<main><nav><a href="/">Hermes</a> / <a href="/whoami">Identity</a></nav>
<h1>My profile</h1>
<p>Saved on Lugh for your linked account. Only add details you want to keep here.</p>
<p role="status" id="status">Checking your session…</p>
<form hidden method="post" action="/profile" autocomplete="off">
<p>Hermes uses your preferred name, work and general preferences in Nabu main chats.
Other fields stay out of automatic prompts. Keep sensitive details out of automatically shared fields.</p>
<label><input type="checkbox" name="awareness" value="off"> Disable automatic sharing</label>
<fieldset><legend>About you</legend>
${Object.entries(fields).map(([k, label]) =>
  (k === "occupation" ? '</fieldset><fieldset><legend>Work</legend><p>Leave any field blank if you prefer. Only include details you can share with Hermes.</p>' : "") +
  (k === "preferences" ? '</fieldset><fieldset><legend>Preferences</legend>' : "") +
  (k === "address" ? '<button type="button" id="review" hidden>Review remembered preferences</button><div id="excerpts"></div></fieldset><fieldset><legend>Private details</legend><p>Excluded from the chat summary.</p>' : "") +
  `<p><label>${label}<br><textarea name="${k}" maxlength="2000" rows="${["responsibilities","preferences","learned","address","household"].includes(k) ? 3 : 1}" cols="32"></textarea></label></p>`
).join("")}
</fieldset>
<fieldset><legend>Long-term memory</legend>
<p>For private chats only. The memory service is shared across this owner’s conversations.</p>
<p><label><input type="checkbox" name="recall"> Search past memories for each new message</label></p>
<p><label><input type="checkbox" name="record"> Save my messages and final replies for later learning</label></p>
<p>Saving can retain sensitive text and replies. Deleting this profile does not erase memories.
Start a message with <code>private:</code> to skip both operations for that turn.</p>
<p>To share one additional field for a turn, put <code>profile: location</code>, <code>profile: learned</code>,
<code>profile: name</code>, <code>profile: address</code> or <code>profile: household</code> alone on the first line.
Add your question below. These turns skip memory. Replies remain in the chat.</p></fieldset>
<p><button>Save profile</button> <button type="button" id="remove">Delete profile</button></p>
<details><summary>Preview for chat</summary>
<p>Review and copy this into a conversation to share it. This preview also includes fields outside automatic sharing.
Deleting your profile leaves shared chat messages intact.</p><pre></pre></details>
</form></main>
<script nonce="${request.nonce}">
${resumeScript("profile")}
const form = document.querySelector("form");
const statusLine = document.querySelector("#status");
const review = document.querySelector("#review");
const excerpts = document.querySelector("#excerpts");
const removeButton = document.querySelector("#remove");
const labels = ${JSON.stringify(fields)};
const key = ${JSON.stringify(SIGN_IN_STORAGE)};
const token = localStorage.getItem(key);
let revision = null;
function preview() {
  const entries = [...new FormData(form)].filter(([key,value]) =>
    ["name","nickname","occupation","industry","jobTitle","department","responsibilities","location","preferences","learned"].includes(key) && value.trim());
  document.querySelector("pre").textContent = entries.map(([k,v]) => labels[k]+": "+v).join("\\n");
}
async function update(action) {
  const body = {action, revision};
  if (action === "save") body.data = Object.fromEntries(new FormData(form));
  form.inert = true;
  statusLine.textContent = "Checking your profile…";
  try {
    if (!token && action === "read") return signIn();
    if (!token || token !== localStorage.getItem(key)) throw new Error();
    const response = await fetch("/profile", {
      method:"POST", redirect:"error", body:JSON.stringify(body),
      headers:{"Content-Type":"application/json", Authorization:"Bearer "+token}
    });
    if (response.status === 401 && action === "read") return signIn(token);
    if (response.status === 503 && action === "review") {
      statusLine.textContent = "Memory search unavailable. Your edits are unchanged.";
      return;
    }
    if (response.status === 409) {
      statusLine.textContent = "This profile changed elsewhere. Reload before editing again.";
      return;
    }
    if (response.status === 400) {
      statusLine.textContent = "Enter at least one field or choose Delete profile.";
      return;
    }
    if (!response.ok) throw new Error();
    const result = await response.json();
    verifiedSession();
    excerpts.replaceChildren();
    if (action === "review") {
      statusLine.textContent = result.hits.length ? "Compare these excerpts with your preferences. Edit the fields above and save to keep changes." : "No matching excerpts.";
      for (const hit of result.hits) {
        const p = document.createElement("p");
        p.textContent = hit.date + " — " + hit.content;
        excerpts.append(p);
      }
      return;
    }
    review.hidden = result.data.recall !== "on";
    revision = result.revision;
    form.elements.namedItem("awareness").checked = result.data.awareness === "off";
    for (const option of ["recall", "record"]) form.elements.namedItem(option).checked = result.data[option] === "on";
    for (const key of Object.keys(labels)) form.elements.namedItem(key).value = result.data[key] || "";
    removeButton.disabled = !revision;
    form.hidden = false;
    preview();
    statusLine.textContent = action === "delete" ? "Profile deleted." :
      revision ? (action === "read" ? "Profile loaded." : "Profile saved.") : "Create your profile by saving at least one field.";
  } catch {
    form.hidden = true;
    statusLine.textContent = "Could not verify your profile. Check your linked account and reload.";
  } finally { form.inert = false; }
}
form.oninput = () => { preview(); statusLine.textContent = "Unsaved changes"; };
form.onsubmit = event => { event.preventDefault(); update("save"); };
review.onclick = () => update("review");
removeButton.onclick = () => { if (confirm("Delete all saved profile fields?")) update("delete"); };
addEventListener("storage", event => { if (!event.key || event.key === key) location.reload(); });
addEventListener("pageshow", event => { if (event.persisted) location.reload(); });
update("read");
</script></html>`,
});

// Roam's content policy accepts same-origin stylesheets.
const css = new TextEncoder().encode(`
body { margin: 0; background: #151719; color: #eef1f3; font: 1rem/1.5 system-ui,sans-serif; }
main { max-width: 44rem; margin: auto; padding: 2rem 5vw 4rem; }
a,summary,legend { color: #86d5fb; }
h1 { margin-bottom: 0; letter-spacing: -.03em; }
p { margin: .65rem 0; }
#status { color: #acdaba; }
fieldset { margin: 1.5rem 0; border: 1px solid #474e52; border-radius: .8rem; padding: .6rem 1.3rem; min-width: 0; }
legend { padding: 0 .5rem; font-weight: 600; }
textarea { display: block; box-sizing: border-box; width: 100%; margin-top: .35rem; resize: vertical;
  background: #222629; color: inherit; border: 1px solid #51575d; border-radius: .4rem; padding: .6rem; font: inherit; }
button,summary { cursor: pointer; }
button { background: #86d5fb; color: #13242d; font: inherit; font-weight: 600; padding: .6rem 1rem;
  border: 0; border-radius: .5rem; margin-bottom: .5rem; }
#remove { background: transparent; color: #ffb4ab; }
#remove:disabled { display: none; }
pre { white-space: pre-wrap; overflow-wrap: anywhere; }
`);

export const stylesheet: HttpRoute = async () => ({
  kind: "bytes", mime: "text/css; charset=utf-8", size: css.length, inline: true,
  read: async (offset, length) => css.subarray(offset, offset + length),
});
