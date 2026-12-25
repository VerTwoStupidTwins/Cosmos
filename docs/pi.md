# Hermes on Pi Roam

Hermes is the agent's name. Pi Roam is its runtime on Lugh. The first release provides a private
browser workspace using Nabu's existing `main` route. Pi's own tools may operate as the service
account. No Cosmos MCP tools, memory hooks, Telegram bridge or voice features are installed in Pi yet.

## Switch and sign in

1. Finish open tasks and resolve outstanding approvals first. Save any schedules, credentials inventory
   and conversation exports you need from the old application. Verify a recent PostgreSQL and Lugh
   state backup. This switch does not migrate chats or schedules.
2. From a clean main run `rebuild-lugh`. Check `systemctl is-active pi-roam memory notes-index notes-campaigns-index`
   on Lugh. The old gateway, dashboard, host broker and Telegram approvals should be inactive.
3. Open a private tunnel from your desktop and leave it running.

   ```sh
   ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:8799:127.0.0.1:8799 lugh
   ```

4. In another terminal on Lugh, run the following as the owner. The second command prints a private
   sign-in link for the running Pi. Keep the link out of tickets and logs. Never start another
   background instance while the service is down.

   ```sh
   systemctl is-active --quiet pi-roam && sudo -u pi-roam -H /run/current-system/sw/bin/pi-roam --pi hermes
   ```

5. Open that link on the desktop with the tunnel. Select **Hermes (Nabu main)**. Try a short conversation,
   reload the page, and confirm the session remains available. Check the loaded provider on Lugh with
   `sudo -u pi-roam -H /run/current-system/sw/bin/pi-roam config check --pi hermes`.
6. Rebuild Brigid, Odin and Tenjin to remove the old desktop clients. The model servers stay in place.
   No new DNS, NetBird policy, OIDC client or vendor account is required.

The service uses `/var/lib/pi-roam`, covered by the existing Lugh backup. The provider is managed by
[pi.nix](../modules/features/pi.nix). The service permits loopback and Nabu's mesh IP. This is an
address restriction, not per-service authorization. Local listeners may still be reachable from built-in
tools. Keep this workspace owner-only. Review shell, file, code-mode and plugin permissions before
introducing outside messages, autonomous jobs or shared users.

## Data and authority

- PostgreSQL, pgvector, the memory MCP endpoint, pending indexing and both vault indexers remain.
  The new agent has no direct database grant. Explicit service integration and automatic recall come next.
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
| 1 | Memory | Keep the Rust service and PostgreSQL schema. Write a Pi adapter. Recall once per accepted message, reuse on retries and store one exchange per answer. Verify synthetic recall across a restart. |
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
