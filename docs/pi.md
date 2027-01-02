# Hermes on Pi Roam

Hermes is the agent on Lugh. It uses Nabu's `main` model. The welcome page shows the signed-in
person's name. Changing that name does not change the agent's identity.

## Migrate the NetBird hostname

1. Before rebuilding Lugh, add these exact callback URLs to the existing OAuth2 Proxy
   client in Pocket ID. Keep the original auth.gatica.one callback for rollback.
   Never register a wildcard or the external gateway as a callback.

```text
https://alertmanager.gatica.one/oauth2/callback
https://bazarr-anime.gatica.one/oauth2/callback
https://bazarr.gatica.one/oauth2/callback
https://bookshelf.gatica.one/oauth2/callback
https://frigate.gatica.one/oauth2/callback
https://garage.gatica.one/oauth2/callback
https://hermes.gatica.one/oauth2/callback
https://home.gatica.one/oauth2/callback
https://prometheus.gatica.one/oauth2/callback
https://prowlarr.gatica.one/oauth2/callback
https://radarr-anime.gatica.one/oauth2/callback
https://radarr.gatica.one/oauth2/callback
https://sabnzbd.gatica.one/oauth2/callback
https://shoko.gatica.one/oauth2/callback
https://sonarr-anime.gatica.one/oauth2/callback
https://sonarr.gatica.one/oauth2/callback
https://whisparr.gatica.one/oauth2/callback
```

   For future SSO sites, register the corresponding callback before enabling the site.
   Check the current list with `nix eval --json .#nixosConfigurations.lugh.config.services.oauth2-proxy.nginx.virtualHosts --apply builtins.attrNames`.
2. Rebuild Lugh. Verify private sign-in on Hermes and another protected site. Check
   the new cookie is named `__Host-cosmos`, has path / and has no Domain attribute.
   The old domain cookie could reach the public proxy before Nginx can strip it.
   Clear old `_oauth2_proxy` cookies for gatica.one in all browser profiles before
   using the new public name, or wait seven days after the last old cookie was issued.
3. In NetBird add a second HTTPS service on the verified domain `roam.gatica.one`
   with the subdomain blank. Copy the settings below, including owner-only SSO.
   Retain CrowdSec enforcement and the US allowlist. Keep the first service active.
4. In Spaceship add CNAME `roam` pointing to `eu1.netbird.services`. Keep the verified
   `*.roam` record. Do not replace an existing conflicting record without reviewing it.
   Off mesh, verify TLS, the signed-out redirect to NetBird and the pairing flow below.
   For rollback disable the new service and remove its exact DNS entry before reverting
   the cookie change. Keep host-only cookies while any public proxy names remain under
   gatica.one.

## Pair a browser through NetBird

Outside the mesh, open https://roam.gatica.one. The original
https://cosmos-hermes-test.eu1.netbird.services remains available during migration.
Each origin needs its own browser pairing. On the mesh, Blocky resolves the new name
to Lugh, which redirects to private Hermes. Use the original external URL or disconnect
from the mesh to test browser pairing.

Both external services use NetBird SSO.
Keep it restricted to a verified owner-only user group. Forward the original Host header
to Lugh over HTTP on mesh port 18800 with service authentication inherited at every path.
Leave redirect rewriting off. The port accepts mesh clients permitted by NetBird policy,
so the application checks the paired Pi session independently of the edge login.

1. On a private device, sign in at https://hermes.gatica.one with the linked Pocket ID.
2. In a fresh private browser window on the external device, complete NetBird SSO and select
   **Get browser code**. Leave the tab open.
3. On the private device open https://hermes.gatica.one/approve and enter the code within
   three minutes. Only approve a request you just started yourself. This grants full owner
   access, including tools, conversation history and Knowledge.
4. Check the existing workspace and open Knowledge. Sign out of Pi and NetBird when finished
   and close all private windows. A managed device may record credentials or anything
   displayed, including private answers.

### End a paired browser session

Open [Browser access](https://hermes.gatica.one/approve) from a signed-in private
device. Under **Paired browsers**, identify the session by its pairing time and
last use, select **End session** and confirm. Refresh after a new pairing. Pi also
lists sign-ins in **Your settings → Sign-ins and security → Sign-ins**.

The three-minute code authorizes one pairing. Each NetBird browser session ends
eight hours after issuance, including while active. Deploying this change ends
existing paired sessions already older than eight hours. Restarting Pi preserves
the original deadline. Private Pocket ID sessions retain their usual lifetime.

Ending a session closes its live connections and rejects reuse of the token.
It does not sign out NetBird, erase downloaded data or cancel work already running.
Pair again to restore access.

Disable the NetBird service to stop new public connections. Revoke the paired Pi session
separately. Pocket ID and the approval page remain private. A Pi restart cancels pending
requests. No additional OAuth callbacks, public DNS records or secrets are needed.

See [execution controls](pi-execution.md) and the [memory refinement backlog](pi-memory-refinements.md).

## Knowledge in Pi Roam

Sign in with the linked Pocket ID account and select **Knowledge** on the home screen.
You can also [open Knowledge directly](https://hermes.gatica.one/?app=cosmos.hermes.knowledge).
Browse a collection or search the live index. Open **Connection map** on a page to follow
related entries and sources. The browser renders text locally and ignores embedded web content.
The library lives on Nisaba and the index runs on Lugh. Odin can be offline.

**Inbox** lists the remaining folders. Enter a folder filter to see files.
**Batches** shows book reports and **Receipts** shows recent ingestion requests.
Start new ingestion in Hermes chat. Viewing the inbox never starts a job.

1. Open **Review** and select a wiki or enter its slug. Check for missing proposals.
2. Preview all pending books for that wiki, including any from earlier batches. Check whether
   the preview creates a wiki or extends it. Read the included book list and unified diff.
3. Leave the books pending if anything needs revision. Otherwise tick the review checkbox,
   choose **Approve and publish drafts**, then confirm the wiki and book count.
4. Check status again after indexing. If the response was interrupted, check status before retrying.

App previews expire in one hour. A newer app preview for that wiki replaces the previous one.
Chat previews have their own approval codes. Changed sources or wiki edits require a new review.

## Coding in Hermes

Use the `main` model in a private session in audit mode. Send a plain text message without
attachments or mentions. The worker asks Hermes to call `cosmos_code` once per coding task.
Check the tool result for the reviewers and outcome. A normal chat reply alone does not
establish that a review ran.

```text
code public: Implement a Python parser for escaped dots and quoted fields.
Use the existing split_paths signature. Include tests for dangling backslashes.
```

The first line after `code public:` is the public brief (up to 2,000 characters).
GPT-6.3 Astra plans from that line. Keep private context on later lines. Qwen4 on
`engine404` implements the change and Mistral on `nano` reviews it. A revision goes back
to Qwen. A design escalation or two unsuccessful reviews request an alternative from
Astra using the same public brief. The tool sends no code, review or chat history to
Astra unless you include it in that first line. There are at most three implementation
attempts and one escalation.

Use `code: Fix the parser and suggest regression tests` for local planning and up to two
implementation attempts. Ordinary coding requests also default to local models.
The workflow returns a proposal. Ask Hermes to apply it and run checks in a permitted
workspace if desired. It gains no new access to a desktop checkout. Normal Pi history
and memory settings still apply. The `private:` and `profile:` commands do not invoke
this workflow.

After rebuilding Lugh, open a fresh session. Local coding requires no cloud account.
For public planning, sign in once from a desktop with the ChatGPT account you want to use.

```sh
ssh -t -o ExitOnForwardFailure=yes -L 127.0.0.1:1455:127.0.0.1:1455 lugh.netbird.cloud 'sudo -u hermes-astra /run/current-system/sw/bin/hermes-astra-login'
```

Open the printed URL locally and keep SSH open until sign-in finishes. The planner stores
its own credential under `/var/lib/hermes-astra`, excluded from backups. The book reader
retains its separate login. The worker determines the public brief from the human input.
The planner socket accepts one line of text and a retry flag. Like other Pi service
sockets, it is accessible to processes running as the Pi account. Keep shell permissions
restricted to trusted sessions.

## Work on Cosmos in Pi

After rebuilding Lugh, start a fresh private Hermes session with the main model.
Ask “Use cosmos_repo to find the module that configures Pi Roam on Lugh.”
This browses the public Forgejo main branch. Changes on a desktop are invisible
until pushed. For a checked change, begin a new message with one of these prefixes.

```text
cosmos: In docs/pi.md add a sentence explaining where Brigid mounts the book inbox.
```

```text
cosmos public: Plan a documentation change explaining the book ingestion workflow.
Limit the change to docs/knowledge.md and check the existing workflow first.
```

The first example stays local. The second shares only its first-line brief
with Astra, including on escalation. Keep private details out of the patch.
Hermes selects up to eight text files from modules/, docs/ and README.md.
It can add files and replace unique passages. The service excludes secrets,
workflows, links and Git metadata. It uses disposable clones of the same
revision for each step and leaves the desktop checkout alone.

Qwen proposes edits. The workspace checks Git whitespace and runs nixfmt and
deadnix on Nix changes, syntax checks on Python and shell, and JSON parsing
as applicable. Mistral reviews the resulting diff. A passing patch can be
inspected for 24 hours in the same conversation. Ask “Show the full diff for
patch <id>.” Check the diff for correctness and private data. These local
checks do not run the project's test suite or build hosts.

### Forgejo publication

Ask Hermes “Use cosmos_repo with view access to check your Forgejo account
and Cosmos permissions.” This checks identity, repository write access and
the main branch push restriction without sending a patch. Keep Hermes a
Write collaborator on Cosmos and restrict pushes and merges on main to
the owner.

On Lugh, `forgejo-hermes-account.service` reuses the original Hermes
account and `/var/lib/hermes-forgejo/token`. It creates a missing account
and generates a token only if the file is missing or empty. The workspace
receives a private copy through systemd credentials. No SOPS key is needed.
A revoked token is preserved until an administrator revokes any remaining
old credential in Forgejo, moves the stale file aside and restarts the
provisioning service. Repeat the access check after rotation.

Send `Open PR <id>` alone in the original conversation after inspecting the
patch. A separate verifier checks the direct human message. Changed main
requires a fresh proposal. Each publication attempt uses a unique
`agent/hermes-<id>` branch. If the push or API response is uncertain, check
Forgejo for that branch and its pull request before asking for a new patch.
Review CI in Forgejo. The owner merges and deploys.

## Link Pocket ID once

1. Rebuild Lugh and use the browser already signed in to the existing Pi owner at
   [Hermes](https://hermes.gatica.one). Keep the same browser profile and HTTPS origin.
2. Open [Pocket ID sign-in](https://hermes.gatica.one/_pi-roam/sign-in/pocketid/) or the Hermes card
   on the Cosmos homepage. Confirm the account shown belongs to you before choosing **Link this account**.
   This grants future sign-ins with that account full access to the existing Pi owner.
3. Test in a separate private window through the same link. Sign in through Pocket ID. You should
   see the existing workspace and conversation history without another command on Lugh.

The domain root offers **Continue with Pocket ID** when signed out. Roam and Pocket ID keep separate
sessions. Sign out of both before handing a browser to someone else. Do not share a browser profile
between users. The integration links one account and never creates users or changes an existing link.
A replacement Pocket ID account needs a separate recovery procedure, even if the email is unchanged.

### Verify the account mapping

Open [Hermes identity](https://hermes.gatica.one/whoami) in a signed-in browser and again after
signing in through Pocket ID in a private window. Compare `person_id` locally. Both sessions should
show the same value, `linked: true` and provider `pocketid`. The provider describes the verified
account link, regardless of how the Pi session started. `profile_id` is null until the first save.
The check never creates a link. A mismatched account receives no identity data.

### Manage your profile

Open [My profile](https://hermes.gatica.one/profile) from the identity page. Sign in through
Pocket ID first. All fields are optional. Save a harmless preference and compare the profile ID
in two signed-in browsers. The first save assigns a random ID. Edits preserve it. Clear a field
and save to remove that detail, or choose **Delete profile** to remove the entire record.
A new profile gets a new ID. Reload before editing if another tab changed the record.

The server verifies the linked Pocket ID and Pi session on each request and selects the record by
Pi person ID. A browser cannot choose a different person. A profile belongs to the user. Editing it
leaves the agent personality, sign-in link and memory service unchanged.

Opening `/profile` or `/whoami` without a Pi session takes you to **Continue with Pocket ID**.
After signing in you return to that page. This happens once per visit. A rejected account or
an interrupted save needs your attention. No write is replayed.

### Automatic profile sharing

For direct messages to Nabu main, the worker checks the latest user input in up to 32 recent
entries. It uses Roam's recorded author in this conversation and checks that the outgoing
sender matches. When identity is unclear or the database is unavailable, the request continues
without profile context. A background task or subagent cannot choose a profile by writing a
sender tag in chat.

The Work section keeps the previous Work entry as Employer. Job title, industry, department
or team, and main responsibilities are optional. Empty fields are omitted from the prompt.
Automatic sharing includes up to 160 characters of employer, 100 of industry, 120 each of
job title and department, 400 of responsibilities, 80 of preferred name and 512 of
general preferences. Keep sensitive information out of these fields. The worker adds this
context once near the first matching message to keep the prefix stable across follow-ups.
Changing the profile can invalidate the cache after that point. The worker leaves the stored
transcript unchanged, though replies may repeat personal information. To opt out, check
**Disable automatic sharing** and save. Changes apply to subsequent requests.

Full name, location, learned preferences, address and household details stay out of automatic
sharing. Record learned preferences yourself after review. **Preview for chat** lets you copy
a broader summary including name, location and learned preferences. Check it before sharing.
Deletion does not erase chat history or backups.

After rebuilding Lugh, set a harmless, distinctive preferred name and start a fresh chat with
Nabu main. Ask what preferred name is on file. Disable automatic sharing and repeat in a new
chat, then restore your settings. Use fresh chats so earlier answers cannot supply the name.

The SQLite file at `/var/lib/pi-roam/hermes-profiles.sqlite` is private to the Pi service account
and unencrypted at the application layer. Host administrators and tools running as that account
can read it. Keep this workspace owner-only and keep credentials out of the profile.

### Recovery before pairing

If no HTTPS browser has an owner session, sign into Pocket ID first. On Lugh, generate a one-use
link and open it privately within ten minutes. Return to step 2. Keep the output out of chat and logs.

```sh
systemctl is-active --quiet pi-roam && sudo -u pi-roam -H /run/current-system/sw/bin/pi-roam --pi hermes | sed 's|http://127.0.0.1:8799/|https://hermes.gatica.one/|g'
```

For local recovery, use `ssh -N -L 127.0.0.1:8799:127.0.0.1:8799 lugh` and the original link
without the sed pipe. Loopback and HTTPS sign-ins have different browser storage.

### Profile identity

The provider asks Lugh's OAuth2 Proxy to validate the session and group membership. Its OIDC user
claim must remain the Pocket ID subject. The provider combines the issuer and subject and uses
Roam's persistent identity mapping to find the same Pi person. Profile code should use that verified
person ID from the authenticated principal. Display names, model prompts and emails are unsuitable
as keys. No account identifier or profile value is stored in the flake.

## What the plugin does

The private site accepts owner devices on the mesh. Nginx terminates TLS, gates the site with Pocket ID
and forwards WebSockets. Only the exact favicon probe skips Pocket ID. The server plugin admits
both HTTPS hosts and advertises the private origin for shared links. Roam stays on loopback.

The worker adds a stable identity section. For each model response it emits `cosmos.inference` with
elapsed milliseconds, token counts, cache reads and the stop reason. The interval covers a request
attempt through the terminal response, excluding tool execution. It does not measure time to first
token. Query and response text are omitted. This is a diagnostic record, not a metrics dashboard.

## Profile details and long-term memory

Use a private owner-only chat with Nabu main. For an additional field, put one of
`profile: location`, `profile: name`, `profile: learned`, `profile: address` or `profile: household`
on the first line and the question on the next line. The worker checks the recorded sender
and reads that field for the current request. It does not grant a standing permission to the
model. This works independently of sharing the automatic profile summary.

In [My profile](https://hermes.gatica.one/profile), choose the **Long-term memory** settings
and save. Both default to off, independently of automatic profile sharing. They apply across
the owner's Pi sessions. The Rust service searches one owner-wide store, including older sources.
Room IDs help it skip recent exchanges and group conversations. They do not isolate users.
Keep these options off in shared workspaces.

- **Search** calls `auto_recall` with up to 1,200 characters of the new message. The worker
  reuses the lookup across tool rounds and retries for the same input and profile revision.
  Up to five 800-character excerpts go to main as historical data. Search stops waiting after
  five seconds. **Review remembered preferences** runs a separate search and displays excerpts
  for comparison. Edit and save preferences yourself. Recall cannot rewrite the profile.
- **Save** submits plain user text and final answer text to `index_exchange` after a completed
  answer. It excludes reasoning and intermediate tool messages. Limits are 3,000 and 2,500
  characters respectively. The session, conversation and input identify a duplicate delivery.
  Recording is best effort. An interrupted worker or failed submission can lose an exchange.
  The memory service retries pending indexing after acceptance and checks every five minutes
  for conversations quiet for 30 minutes. That schedule does not check inference-server load.
- Start a message with `private:` or use the field request above to skip automatic recall and
  recording for that turn. These controls do not remove chat history, disable manual tools or
  prevent later replies from repeating details. Deleting a profile leaves memories intact.
  Only plain direct inputs are supported. Attachments, expanded mentions and chat digests are
  skipped. The last 32 entries must still contain the input.

After rebuilding Lugh, test with a harmless distinctive preference. Enable both settings,
save and mention it in a new chat. After indexing, ask about the topic in a different session.
Check the answer against the original statement. Recall is ranked, so an item can miss the
score cutoff. Check the Pi journal for `cosmos.recall unavailable` or `cosmos.exchange unavailable`
if the service cannot be reached. The smoke test uses a disposable MCP substitute.

## Optional manual recall

In a private session's Settings, add an MCP server at the session level. Select the program on
**This device** (Lugh), use alias `memory`, command `/run/current-system/sw/bin/pi-memory` and
no arguments. Use an owner account with permission to run programs on that device. Keep it out of
Global and any shared place. Ask Hermes to use `recall` for a known topic. Remove the server from
the session to disconnect it. Existing tool results remain in the transcript.

The adapter exposes one read-only operation. It uses the memory service's short scored search,
limits each query to 1,200 characters, returns at most five 800-character excerpts and stops waiting
after 15 seconds. A partial result means the backend reported degraded search. No matches and a
failed lookup are distinct. This manual adapter is independent of both automatic options.
The adapter limits the tool surface. It cannot isolate other local processes from the memory endpoint.

The service uses `/var/lib/pi-roam`, covered by the existing Lugh backup. The provider is managed by
[pi.nix](../modules/features/pi.nix). The service permits loopback and Nabu's mesh IP. This is an
address restriction, not per-service authorization. Local listeners may still be reachable from built-in
tools. Keep this workspace owner-only. Review shell, file, code-mode and plugin permissions before
introducing outside messages, autonomous jobs or shared users.

## Inspect a conversation from the operator account

After rebuilding Lugh, use the local socket through SSH. The first command returns session and
conversation identifiers, input counts and latest input times in UTC. Pick one pair for the second
command. Use the returned `before` value with `--before ID` for an older page.

```sh
ssh lugh hermes-history list
ssh lugh hermes-history show SESSION CONVERSATION --limit 5
```

The operator account can inspect conversations across workspaces. This assumes a single-owner
installation. The reader does not check Pocket ID roles. Disable the module before sharing the
installation with other people. Treat all output as private, untrusted data. Even ordinary messages
can contain sensitive information or quote earlier conversations.

The reader groups entries by typed human input. It skips private and profile commands, attachments,
chat digests, expanded mentions, system prompts and reasoning blocks. It returns tool names, errors
and timings when recorded. Only `cosmos_host_check` includes selected arguments and result text.
Pages contain up to 100 turns. Input text is capped at 4,000 characters, assistant text at 8,000 per
block and diagnostic results at 8,192 per block. The reader uses the pinned Durable schema and opens SQLite read-only.
It has no HTTP endpoint, no arbitrary file or SQL input and no write operation.

Check `skip_reasons` in the listing for aggregate store errors. A skipped directory does
not necessarily represent a conversation. If SQLite cannot open a store read-only because
its WAL index needs rebuilding, the reader retries on a private temporary copy of the database
and write-ahead log. This fallback skips changing files, pending rollback journals and copies
over 64 MiB. No copy is retained after the service exits. Deleted sessions cannot be recovered
from the live stores by this command.

## Data and authority

- PostgreSQL, pgvector, the memory MCP endpoint, pending indexing and both vault indexers remain.
  The new agent has no direct database grant. Automatic recall and recording are independent owner opt-ins.
- Keep the former application state, incident history, SSH key and encrypted credentials for recovery.
  Removing a service does not revoke third-party tokens or erase its data. Review unused tokens before
  retiring them. Never import the former home as Pi's home.
- The `hermes-hosts` identity retains the SSH key. The restricted `hermes-diag` and `hermes-run`
  accounts, forced command, remote socket and mesh policy remain. Pi cannot use the key through its
  service identity. See the [host diagnostics](pi-execution.md#host-diagnostics).
- Use owner SSH for other operations and [local NetBird approvals](netbird-management.md). Host mutations,
  incident automation and scheduled agent jobs are paused. Telegram approvals cover only detailed host overviews.
- Roll back using the previous system generation if needed. Stop new work first, review pending side
  effects and verify only one agent handles inbound work. Preserve Pi state for diagnosis.

## Tool review queue

Each row is a review decision for the first release. Before enabling a tool, test its input schema,
result size, cancellation, timeout, workspace isolation and failure path. Record the measured latency
and permissions. For writes, also test owner denial, changed arguments and replay after a crash.

| Order | Capability | Approach and first acceptance test |
|---|---|---|
| 1 | Model and context | Keep Radiance and llama-swap. Trace time to first token, generation, compaction and retries. Helper and vision share main's capacity. |
| 1 | Memory | Keep the Rust service and PostgreSQL schema. Track follow-up tests in the memory refinement backlog. |
| 1 | Embedding and reranking | Compare idle and loaded p95 under both indexers. Test smaller background batches before adding a queue. Track wait separately from inference. |
| 1 | Pi shell, files, code mode and plugins | Check live tool events and place switches. Enforce privileged actions outside the plugin. |
| 2 | Hosts and remote executor | Verify read-only coverage on each host. Keep credentials in the broker. |
| 2 | Approval model and Telegram | Review the decision adapter against Pi's interfaces. Park human decisions outside inference. Bind each approval to identity, target, arguments, expiry and single use. |
| 2 | Monitor, observe and Grafana | Compare overlapping metrics, logs and alerts. Choose a minimal read-only interface and test truncation and redaction. |
| 2 | Incidents, alerts and schedules | Preserve historical records. Design idempotent delivery and a single scheduler. Simulate restart during an incident. |
| 2 | NetBird | Keep owner CLI access. Test drift previews with read-only credentials before considering approval integration. |
| 3 | Notes, campaigns, inbox, filing, wiki and research | Retain the indexers. Review each scope separately. Test cross-vault denial and diff approval. Keep capture separate from editing. |
| 3 | Figures and attachments | Check media type, size, path containment, deduplication and ownership before allowing writes. |
| 3 | Forgejo, Git, NixOS and code tools | Start with isolated checkouts and read-only queries. Preserve local merges, owner deployments and explicit review of writes. |
| 3 | Web, browser, Context7, RSS and research routing | Review network disclosure, untrusted content, provider choice and provenance. No automatic external fallback. |
| 3 | Blender and FreeCAD | Review the existing sandbox and command surface. Require a deliberate session and a test document before enabling either adapter. |
| Later | Speech to text | Prioritize recording to reviewed note drafts, with transcription confidence and source audio retention controls. Keep subtitle transcription independent. |
| Later | Text to speech | Leave Emma available on Nabu. Revisit after the note workflow. |

Run `nix run .#pi-smoke` to test the pinned server and provider config.
The test uses an isolated home and does not contact the live model. Historical integrations can be inspected
with `git show 64acbe3:docs/hermes.md`, `git show d2229d2:modules/features/pi-agent/src/main.ts`
and `git show a04b207:modules/features/agent/src/web.ts`.

### Finish existing book batches

Ask Hermes in a private chat to review pending books and show a preview per
wiki. Request changes or inspect the diff, then reply with each displayed
approval line separately. Ask for indexing status after publication.
See [Finish a batch in Pi](knowledge.md#finish-a-batch-in-pi).
