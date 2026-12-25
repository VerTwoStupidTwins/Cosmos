# Hermes on Pi Roam

Hermes is the agent on Lugh. It uses Nabu's `main` model. The welcome page shows the signed-in
person's name. Changing that name does not change the agent's identity.

## Sign in from an owner device

1. After `rebuild-lugh`, open [Hermes](https://hermes.gatica.one) over NetBird. Complete Pocket ID
   sign-in before opening a Pi link. Pi stores browser credentials separately for each origin.
2. For the first visit in a browser, run this on Lugh. The link signs you in as the Pi owner.
   Use it privately in the same browser within ten minutes. Never paste the output into a ticket or chat.

   ```sh
   systemctl is-active --quiet pi-roam && sudo -u pi-roam -H /run/current-system/sw/bin/pi-roam --pi hermes | sed 's|http://127.0.0.1:8799/|https://hermes.gatica.one/|g'
   ```

3. Select **Hermes (Nabu main)**. Start a new conversation, ask for a short response, then reload.
   Check that the session remains available. Signing out of Pocket ID leaves the Pi sign-in separate.

For recovery, run `ssh -N -L 127.0.0.1:8799:127.0.0.1:8799 lugh` locally and use the original
loopback link from the command above without the sed pipe. Never bind this tunnel to all interfaces.

## What the plugin does

The private site accepts owner devices on the mesh. Nginx terminates TLS, gates the site with Pocket ID
and forwards WebSockets. Only the exact favicon probe skips Pocket ID. The server plugin admits
`hermes.gatica.one` and declares its HTTPS origin. Lugh's listener stays on loopback.

The worker adds a stable identity section. For each model response it emits `cosmos.inference` with
elapsed milliseconds, token counts, cache reads and the stop reason. The interval covers a request
attempt through the terminal response, excluding tool execution. It does not measure time to first
token. Query and response text are omitted. This is a diagnostic record, not a metrics dashboard.

## Optional private recall

In a private session's Settings, add an MCP server at the session level. Select the program on
**This device** (Lugh), use alias `memory`, command `/run/current-system/sw/bin/pi-memory` and
no arguments. Use an owner account with permission to run programs on that device. Keep it out of
Global and any shared place. Ask Hermes to use `recall` for a known topic. Remove the server from
the session to disconnect it. Existing tool results remain in the transcript.

The adapter exposes one read-only operation. It uses the memory service's short scored search,
limits each query to 1,200 characters, returns at most five 800-character excerpts and stops waiting
after 15 seconds. A partial result means the backend reported degraded search. No matches and a
failed lookup are distinct. This release neither injects memories automatically nor saves exchanges.
The adapter limits the tool surface. It cannot isolate other local processes from the memory endpoint.

The service uses `/var/lib/pi-roam`, covered by the existing Lugh backup. The provider is managed by
[pi.nix](../modules/features/pi.nix). The service permits loopback and Nabu's mesh IP. This is an
address restriction, not per-service authorization. Local listeners may still be reachable from built-in
tools. Keep this workspace owner-only. Review shell, file, code-mode and plugin permissions before
introducing outside messages, autonomous jobs or shared users.

## Data and authority

- PostgreSQL, pgvector, the memory MCP endpoint, pending indexing and both vault indexers remain.
  The new agent has no direct database grant. Automatic recall and writes remain disabled.
- Keep the former application state, incident history, SSH key and encrypted credentials for recovery.
  Removing a service does not revoke third-party tokens or erase its data. Review unused tokens before
  retiring them. Never import the former home as Pi's home.
- The `hermes-hosts` identity retains the SSH key. The restricted `hermes-diag` and `hermes-run`
  accounts, forced command, remote socket and mesh policy remain. Pi cannot use the key through its
  service identity. Restore mediated access only after testing the approval broker.
- Until then, use normal owner SSH and [local NetBird approvals](netbird-management.md). Host diagnosis,
  incident automation, bot approvals and scheduled agent jobs are paused. Existing monitoring is separate.
- Roll back using the previous system generation if needed. Stop new work first, review pending side
  effects and verify only one agent handles inbound work. Preserve Pi state for diagnosis.

## Tool review queue

Each row is a review decision for the first release. Before enabling a tool, test its input schema,
result size, cancellation, timeout, workspace isolation and failure path. Record the measured latency
and permissions. For writes, also test owner denial, changed arguments and replay after a crash.

| Order | Capability | Approach and first acceptance test |
|---|---|---|
| 1 | Model and context | Keep Radiance and llama-swap. Trace time to first token, generation, compaction and retries. Helper and vision share main's capacity. |
| 1 | Memory | Keep the Rust service and PostgreSQL schema. Test the scoped recall adapter. Recall once per accepted message, reuse on retries and store one exchange per answer. Verify synthetic recall across a restart. |
| 1 | Embedding and reranking | Compare idle and loaded p95 under both indexers. Test smaller background batches before adding a queue. Track wait separately from inference. |
| 1 | Pi shell, files, code mode and plugins | Inventory effective permissions and nested calls. Block alternate paths to privileged actions. Verify policy survives plugin removal. |
| 2 | Hosts and remote executor | Retain restricted accounts and audit the Rust policy. Start with named checks. Keep credentials in the broker. Test an approved action on a disposable target. |
| 2 | Approval model and Telegram | Review the decision adapter against Pi's interfaces. Park human decisions outside inference. Bind each approval to identity, target, arguments, expiry and single use. |
| 2 | Monitor, observe and Grafana | Compare overlapping metrics, logs and alerts. Choose a minimal read-only interface and test truncation and redaction. |
| 2 | Incidents, alerts and schedules | Preserve historical records. Design idempotent delivery and a single scheduler. Simulate restart during an incident. |
| 2 | NetBird | Keep owner CLI access. Test drift previews with read-only credentials before considering approval integration. |
| 3 | Notes, campaigns, inbox, filing, wiki and research | Retain the indexers. Review each scope separately. Test cross-vault denial and diff approval. Keep capture separate from editing. |
| 3 | Figures and attachments | Check media type, size, path containment, deduplication and ownership before allowing writes. |
| 3 | Forgejo, Git, NixOS and code tools | Start with isolated checkouts and read-only queries. Preserve local merges, owner deployments and explicit review of writes. |
| 3 | Web, browser, Context7, RSS and research routing | Review network disclosure, untrusted content, provider choice and provenance. No automatic external fallback. |
| 3 | Blender and FreeCAD | Review the existing sandbox and command surface. Require a deliberate session and a test document before enabling either adapter. |
| 4 | Image generation | Keep both P100s available. Benchmark one-card jobs and a split model before adding a job queue. |
| Later | Speech to text | Prioritize recording to reviewed note drafts, with transcription confidence and source audio retention controls. Keep subtitle transcription independent. |
| Later | Text to speech | Leave Emma available on Nabu. Revisit after the note workflow. |

Run `nix run .#pi-smoke` to test the pinned server and provider config.
The test uses an isolated home and does not contact the live model. Historical integrations can be inspected
with `git show 64acbe3:docs/hermes.md`, `git show d2229d2:modules/features/pi-agent/src/main.ts`
and `git show a04b207:modules/features/agent/src/web.ts`.
