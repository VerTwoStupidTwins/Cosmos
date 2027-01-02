import { approve, begin, browserLabel, externalOrigin, browserPage, redeem } from "./browser.ts";
import { knowledge } from "./knowledge.ts";
import { resumeScript } from "./resume.ts";
import { profile, profileId } from "./profile.ts";
import { editor, stylesheet } from "./editor.ts";
import { SIGN_IN_STORAGE, type PiRoamPrincipal } from "@earendil-works/pi-roam/v1";
import { People, type HttpRequest, type HttpResponse, type HttpRoute } from "@earendil-works/pi-roam/v1/server";
import { SignIns, SignInFlow, type SignInProvider } from "@earendil-works/pi-roam/v1/server/sign-in";
import { hermes } from "./plugin.ts";

const provider = "pocketid";
const origin = "https://hermes.gatica.one";
const issuer = "https://id.gatica.one";
const messages = hermes.messages({ en: { pocket: "Pocket ID" } });
const denied: HttpResponse = { kind: "error", status: 403 };
const noStore = { "Cache-Control": "no-store" };

// Ask the configured OIDC verifier directly. Anyone on loopback could supply a forwarded username.
async function verified(request: HttpRequest) {
  const cookie = request.headers.get("cookie");
  if (!cookie) return;
  const result = await fetch("http://127.0.0.1:4180/oauth2/auth?allowed_groups=cosmos", {
    headers: { cookie, "X-Forwarded-Proto": "https", "X-Forwarded-Host": "hermes.gatica.one" },
    signal: AbortSignal.timeout(4000),
    redirect: "error",
  });
  await result.body?.cancel();
  const id = result.headers.get("x-auth-request-user");
  if (result.status !== 202 || !id || !/^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(id)) return;
  return {
    subject: issuer + "#" + id,
    label: result.headers.get("x-auth-request-preferred-username") || result.headers.get("x-auth-request-email") || id,
  };
}

function page(nonce: string) {
  return `<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Hermes · Pocket ID</title>
<style nonce="${nonce}">
:root{color-scheme:dark;font:17px/1.55 system-ui;background:#18191c;color:#eee}
main{margin:16vh auto;padding:2rem;max-width:30rem}small{color:#80c9eb;letter-spacing:.1em}
h1{line-height:1.2}button{background:#80c9eb;color:#12171b;font:inherit;border:none;border-radius:.5rem;padding:.6rem 1rem;cursor:pointer}
</style><main><small>COSMOS / HERMES</small><h1>Sign in with Pocket ID</h1>
<p role="status" id="status">Checking your account…</p>
<button hidden>Link this account</button></main>
<script nonce="${nonce}">
const key = ${JSON.stringify(SIGN_IN_STORAGE)};
const message = document.getElementById("status");
const button = document.querySelector("button");
async function login(link) {
  button.hidden = true;
  try {
    const token = localStorage.getItem(key);
    const headers = {"Content-Type":"application/json"};
    if (token) headers.Authorization = "Bearer " + token;
    const response = await fetch(location.pathname, {
      method:"POST", headers, body: JSON.stringify({link}), redirect:"error"
    });
    if (!response.ok) throw new Error();
    const data = await response.json();
    if (data.confirm) {
      message.textContent = "Link " + data.label + " to this Pi owner? Only continue if this is your own Pocket ID account. Future sign-ins will grant owner access.";
      button.textContent = "Link this account";
      button.onclick = () => login(data.confirm);
      button.hidden = false;
    } else if (data.token || data.current) {
      if (data.token) localStorage.setItem(key, data.token);
      const next = new URLSearchParams(location.search).get("next");
      location.replace(next === "profile" ? "/profile?resumed" : next === "whoami" ? "/whoami?resumed" : "/");
    } else {
      message.textContent = "This account is not linked. Open the one-time Pi owner link on this browser first, then return here.";
    }
  } catch {
    message.textContent = "Sign-in failed. Check your Pocket ID session and linked account, then reload.";
  }
}
if (new URLSearchParams(location.search).has("prompt")) {
  message.textContent = "Continue to your Hermes workspace.";
  button.textContent = "Continue with Pocket ID";
  button.hidden = false;
  button.onclick = () => login(null);
} else login(null);
</script></html>`;
}

// One server serves all sign-in routes. Serialize the initial check and insert across browser tabs.
let linking = false;
export const pocketID: SignInProvider = {
  name: provider,
  title: messages.message("pocket"),
  routes: {
    "GET /": async (request) => externalOrigin(request.headers) ? browserPage(request.nonce, false) : ({
      kind: "html", body: page(request.nonce), headers: noStore,
    }),
    "POST /": async (request, ctx): Promise<HttpResponse> => {
      const browserOrigin = externalOrigin(request.headers);
      if (browserOrigin) {
        if (request.headers.get("origin") !== browserOrigin ||
            request.headers.get("content-type") !== "application/json") return denied;
        const ticket = await request.json() as { start?: boolean; code?: string; secret?: string } | null;
        if (ticket?.start === true) {
          const value = begin();
          return value ? { kind: "json", headers: noStore, value } : denied;
        }
        if (typeof ticket?.code !== "string" || typeof ticket.secret !== "string") return denied;
        const subject = redeem(ticket.code, ticket.secret);
        if (subject === undefined) return denied;
        if (subject === null) return { kind: "json", headers: noStore, value: { pending: true } };
        const flow = await ctx.get(SignInFlow, {});
        const owner = await (await ctx.get(People, {})).owner({}, ctx);
        const { items } = await flow.identities.ofProvider.page({ provider }, 2, ctx);
        if (items.length !== 1 || items[0]?.person !== owner.person || items[0].subject !== subject) return denied;
        const done = await flow.complete({
          provider, subject, name: owner.name, makes: "none", label: browserLabel, kind: "browser",
        }, ctx);
        return done.kind === "signed-in" && done.person === owner.person
          ? { kind: "json", value: { token: done.issued.token }, headers: noStore } : denied;
      }
      if (request.headers.get("origin") !== origin ||
          request.headers.get("content-type") !== "application/json") return denied;
      const identity = await verified(request).catch(() => undefined);
      if (!identity) return denied;
      const body = await request.json() as { link?: unknown } | null;
      const person = ctx.principal as PiRoamPrincipal | undefined;
      const owner = await (await ctx.get(People, {})).owner({}, ctx);
      const current = person?.kind === "person" && person.person === owner.person;
      const flow = await ctx.get(SignInFlow, {});
      const { subject } = identity;
      if (linking) return denied;
      linking = true;
      try {
        const { items } = await flow.identities.ofProvider.page({ provider }, 2, ctx);
        if (!items.length) {
          if (!current) return { kind: "json", value: { unlinked: true }, headers: noStore };
          if (body?.link === null) return {
            kind: "json", value: { confirm: subject, label: identity.label }, headers: noStore,
          };
          if (body?.link !== subject) return denied;
          await flow.identify({ provider, subject, person: owner.person }, ctx);
        } else if (items.length !== 1 || items[0]?.subject !== subject || items[0].person !== owner.person) {
          return denied;
        }
      } finally {
        linking = false;
      }
      if (current) return { kind: "json", value: { current: true }, headers: noStore };
      if (person?.kind === "person") return denied;
      const done = await flow.complete({
        provider, subject, name: owner.name, makes: "none", label: "Pocket ID", kind: "browser",
      }, ctx);
      return done.kind === "signed-in" && done.person === owner.person
        ? { kind: "json", value: { token: done.issued.token }, headers: noStore }
        : denied;
    },
  },
};

// Navigation cannot send Pi's bearer token. Only the authenticated request returns identity data.
const identityRoutes = {
  "GET /whoami": {
    public: true,
    handler: async (request): Promise<HttpResponse> => ({
      kind: "html", headers: noStore,
      body: `<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Hermes · Identity</title><main><h1>Hermes identity</h1>
<pre role="status">Checking your session…</pre><a href="/profile">My profile</a> · <a href="/">Return to Hermes</a></main>
<script nonce="${request.nonce}">
${resumeScript("whoami")}
(async () => {
  const status = document.querySelector("pre");
  try {
    const token = localStorage.getItem(${JSON.stringify(SIGN_IN_STORAGE)});
    if (!token) return signIn();
    const response = await fetch("/whoami", {
      method: "POST", headers: { Authorization: "Bearer " + token }, redirect: "error"
    });
    if (response.status === 401) return signIn(token);
    if (!response.ok) throw new Error();
    verifiedSession();
    status.textContent = JSON.stringify(await response.json(), null, 2);
  } catch {
    status.textContent = "Could not verify this session. Sign in to Hermes and try again.";
  }
})();
</script></html>`,
    }),
  },
  "POST /whoami": {
    handler: async (request, ctx): Promise<HttpResponse> => {
      const person = ctx.principal as PiRoamPrincipal | undefined;
      const external = externalOrigin(request.headers);
      if (request.headers.get("origin") !== (external ?? origin) ||
          person?.kind !== "person" || !person.signIn) return denied;
      const identity = external
        ? (await (await ctx.get(SignIns, {})).rows.ofPersonByLastUse.page({ person: person.person }, 100, ctx))
          .items.find(row => row.signIn === person.signIn && row.provider === provider && row.label === browserLabel)
        : await verified(request).catch(() => undefined);
      if (!identity) return denied;
      const flow = await ctx.get(SignInFlow, {});
      const { items } = await flow.identities.ofProvider.page({ provider }, 2, ctx);
      const linked = items.length === 1 && items[0]?.person === person.person && items[0].subject === identity.subject;
      if ((external || items.length) && !linked) return denied;
      if (request.path === "/approve") {
        if (external || !linked || request.headers.get("content-type") !== "application/json") return denied;
        const owner = await (await ctx.get(People, {})).owner({}, ctx);
        if (person.person !== owner.person) return denied;
        const body = await request.json() as { code?: string; action?: string; id?: string } | null;
        if (body?.action === "list" || body?.action === "revoke") {
          const sessions = await ctx.get(SignIns, {});
          const paired = [];
          let after: string | undefined;
          do {
            const page = await sessions.rows.ofIdentity.page(
              { provider, subject: identity.subject }, 100, ctx, after === undefined ? {} : { after },
            );
            for (const row of page.items) {
              if (row.label === browserLabel && row.kind === "browser" &&
                  row.principal.kind === "person" && row.principal.person === person.person) paired.push(row);
            }
            after = page.next;
          } while (after !== undefined);
          if (body.action === "revoke") {
            const target = paired.find(row => row.signIn === body.id);
            if (!target || !await sessions.revoke({ person: person.person, signIn: target.signIn }, ctx)) return denied;
            return { kind: "json", headers: noStore, value: { revoked: true } };
          }
          return { kind: "json", headers: noStore, value: {
            sessions: paired.map(row => ({ id: row.signIn, created: row.createdAt, last: row.lastUsedAt })),
          } };
        }
        if (typeof body?.code !== "string" || !approve(body.code, identity.subject)) return denied;
        return { kind: "json", headers: noStore, value: { approved: true } };
      }
      if (request.path === "/knowledge") return linked ? knowledge(request, person.person) : denied;
      if (request.path === "/profile") return linked ? profile(request, person.person) : denied;
      return {
        kind: "json", headers: noStore,
        value: { authenticated: true, provider: linked ? provider : null, person_id: person.person, profile_id: linked ? profileId(person.person) : null, linked },
      };
    },
  },
} satisfies Record<string, { public?: true; handler: HttpRoute }>;

export const accountRoutes = {
  ...identityRoutes,
  "GET /approve": { public: true as const, handler: (async request =>
    request.headers.get("host") === "hermes.gatica.one" ? browserPage(request.nonce, true) : denied) satisfies HttpRoute },
  "POST /approve": identityRoutes["POST /whoami"],
  "GET /profile": { public: true as const, handler: editor },
  "GET /profile.css": { public: true as const, handler: stylesheet },
  "POST /knowledge": identityRoutes["POST /whoami"],
  "POST /profile": identityRoutes["POST /whoami"],
};
