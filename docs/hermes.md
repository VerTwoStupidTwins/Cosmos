# Hermes in the homelab

Hermes Agent is the homelab's agent: a chat gateway, scheduled jobs, MCP tools and a memory service, all running on lugh, the infrastructure server (Ryzen 9 5900X, 128 GB, Arc B580). It comes from the `github:NousResearch/hermes-agent` flake input, pinned in `flake.lock`; the input keeps its own nixpkgs because its patchelf fix only applies to the patchelf in the revision it locks.

The flake builds Hermes without a version, so it calls itself 0.0.0 and plugins that check a minimum version (VCC, the Claude provider, plan mode) are skipped. The repo pins the package as version 1.0.8 (`modules/features/hermes.nix`) — the release the pinned commit builds on — and updates it with the flake input.

The plugins are pinned apart from Hermes, so CI has Hermes answer one message with them on lugh's own settings, against a stand-in for nabu (`modules/features/hermes/plugin-check.py`): an update that breaks a plugin fails its pull request. To run it by hand: `nix build -L .#checks.x86_64-linux.hermes-plugins`.

Two units run on lugh:

- `hermes-agent.service` — the gateway that runs the agent, its scheduled jobs and tools.
- `hermes-backend.service` — the dashboard-mode backend on 127.0.0.1:9119, the loopback behind nginx.

Reach it at https://hermes.gatica.one. nginx (`web.sites.hermes`) terminates TLS with the wildcard certificate, proxies websockets, and allows 400m bodies (Desktop attachments arrive in one frame of up to 384 MiB). Sign in through Pocket ID's OIDC — the "Hermes" client (identity.nix, callback https://hermes.gatica.one/auth/callback) — with the username and password (twins; secrets in sops) as a fallback when Pocket ID can't. The homepage lists Hermes under Apps.

Hermes Desktop runs on tenjin and brigid (`nixos.hermes-desktop`, in each host's `system.nix`): the desktop package from the flake input, `HERMES_DESKTOP_REMOTE_URL=https://hermes.gatica.one`, and the token read at launch from sops (`secrets/common.yaml`, `hermes-desktop-token`, owner twins) — anything passed as `extraEnv` would end up in the Nix store. The phone app talks to the same backend with its own credentials.

Hermes' home and state live under `/var/lib/hermes` (`.hermes`, the `stateDir` option from the input module); its working directory is `/var/lib/hermes/workspace`. User `hermes` is in the `notes` and `systemd-journal` groups (the journal so the host monitor reads logs); user `twins` is in the `hermes` group, to read Hermes' config, logs and skills and to add skills.

## Models

Every model comes from nabu's llama-swap at `http://nabu.netbird.cloud:8080/v1`, reached over NetBird's CosmosModels policy. Clients ask for a role; the roles live in `modules/hosts/nabu/llm.nix`. llama-swap takes no key, but OpenAI-style clients refuse to run without one, so every model is called with the API key `local`.

| Role | Model | Hardware | What it does |
|---|---|---|---|
| main | Qwen4 35B-A3B (abliterated, Radiance IQ4R-V4) | RX 7900 XT, in Radiance | chats, subagents, long work; up to 8 requests at once, 262K a request over one shared cache (Hermes compacts at 131K); reads pictures directly |
| helper, vision | aliases of main | RX 7900 XT, same Radiance instance | names chats, reads pictures, does background jobs |
| transcription | Whisper Medium.en | CPU | speech to text, en |
| speech | Kokoro 82M (Emma) | CPU | text to speech in British English |
| decision | Liquid d1-2B | CPU | judges flagged commands, in one pass, about one second |
| embedding | embeddinggemma-2 | CPU | embeds memory and wiki search |
| reranker | qwen3-reranker-0.6b | CPU | orders search results |

Each auxiliary model is configured for eight CPU threads. Both P100s are available for other work. Bazarr transcribes on Nisaba’s B50 with multilingual Whisper large-v3 and sends subtitle lines to Nabu for translation.

lugh serves its own coder model on its Arc B580 via llama-swap on 127.0.0.1:8080 (`modules/hosts/lugh/llm.nix`): Ornith 1.5 9B, two slots sharing the context so two coding subagents work at once. The card is the games' too: while Wolf streams, llama-swap is stopped (`wolf.pauseWhileStreaming`) and Hermes falls back to nabu's main.

Claude runs through the owner's subscription via the `claude-subscription-directsdk` plugin (`NousResearch/hermes-official-plugins`). Hermes' plugin staging fails on the read-only Nix store, so the plugin is staged as a writable copy at activation; log in once as `sudo -u hermes -H claude auth login`, and `CLAUDE_SUBSCRIPTION_DIRECTSDK_COMMAND` points at the `claude-code` package.

Auxiliary roles have timeouts (`modules/features/hermes/models.nix`): compression on main (900s, `no_progress_timeout` 600 — a large summary spends minutes reading its prompt with no streamed output); title generation, background review, curator and vision on the helper and vision aliases (120s, 300s, 600s, 120s); approval on decision (30s).

## Memory

`modules/features/memory-store.nix` runs a Rust memory server (`modules/features/agent-tools/memory`) serving MCP over HTTP on loopback (port 8095). Its truth — items, topics, exchanges and every change to them — is the `homelab` knowledge database on lugh's PostgreSQL; the index derived from it (pgvector vectors beside a tsvector keyword index) sits in the same database, so anything derived can be wiped and rebuilt from the truth at any time, and inspection is plain SQL. Grafana and the owner read it with psql; notes and Hermes write through their tools. It consolidates conversations once they go quiet, and on its first start it took over the database of the Matrix agent that came before it, then moved that file's points into PostgreSQL once.

Hermes' memory provider is the in-repo plugin `modules/features/hermes/memory-plugin` ("cosmos-memory"): recall for every message, every exchange stored, `memory_*` tools. `COSMOS_MEMORY_URL` points at the service, and Hermes waits for `memory.service` because conversations start with memory's core block. Hermes' built-in MEMORY.md and USER.md are off (`memory_enabled`/`user_profile_enabled` false) — memory is ours.

Automatic recall reranks the first five hybrid search results. The first keeps up to 1,500 characters and the other four get 250 each. The plugin waits up to ten seconds, including pending indexing, and Hermes allows the provider fifteen seconds. Explicit memory searches still rerank up to twenty results with 1,500 characters each.

Vault search by meaning: each vault's sections are indexed under a source type of their own in the same `homelab` database, embedded and reranked by nabu's models, kept in step by a `<collection>-index` service. The notes tools search them via `memory.vaultSearchArgs`. A new source — books next — is an adapter that writes rows here: no new service, no new tooling.

## Vaults and vault tools

`modules/features/notes.nix` holds the owner's Obsidian vaults on lugh: the Notes vault, plus the campaigns vault (`notes.extraVaultPaths.campaigns`). Obsidian's headless client (`ob`), running as the `notes` user, syncs them continuously; the same program's notes watch transcribes handwritten Excalidraw drawings into inbox notes via nabu's vision model.

The vault-writing tools are socket-activated systemd services: `hermes-vault-<name>@` units behind sockets at `/run/hermes-vault/<name>.sock` (mode 0600, `Accept = true`). Each runs as `hermes` with the `notes` group, `ReadWritePaths` limited to its own vault, and `UMask = "0007"` so new notes and figures stay writable by the notes group for sync. Hermes and everything it runs see the vaults read-only; Hermes reaches each tool over a socket (`socat STDIO UNIX-CONNECT`), so its own file and terminal tools can't change a note around the tools' rules. The inbox and research folders take new notes only (`--create-only`); edits and moves wait for the owner.

| Tool | What it does |
|---|---|
| notes | read and search the vaults (excludes create, file_note, discard_note) |
| inbox | create new notes only |
| filing | file_note, discard_note, clear_done — for the nightly job that files the inbox when nobody is there to ask; the owner's review mark is the approval, and a tick in the tasks note is approval too |
| wiki | create-only into the Notes vault's Wiki folder |
| campaign_research | create-only into the campaigns vault's Research folder |
| campaigns | edit and move (excludes create) |
| campaign_inbox | create |
| figures, campaign_figures | one server per vault, so a figure lands beside the notes that embed it (add-only, into the vault's `_attachments/Figures`) |

The vaults' rules live in `Reference/How this vault works` (Notes) and `AGENTS` (campaigns).

## MCP tools

Hermes names each tool `mcp__<server>__<tool>`. The in-repo Rust tools (`modules/features/agent-tools/`, built with `rustPlatform.buildRustPackage`):

| Server | What it gives Hermes |
|---|---|
| observe | metrics, firing alerts and logs from every host, read from Prometheus and Loki on lugh (read-only) |
| monitor | lugh's own health, services, hardware, and config versus the repo — the `host-monitor` package (`modules/features/monitor.nix`), reused as an MCP server |
| netbird | read-only previews with CosmosAuditor and [owner-approved NetBird requests](netbird-management.md) on lugh |
| figures | SVG diagrams Hermes draws, web images, and pictures the owner sent (or the art tool drew before 2026-12-15, still in stateDir `art/`), saved into a vault's `_attachments/Figures` |
| memory | the memory service (above) |

| hosts | every host: named checks, file reads, commands and fixes, with the approval ladder (Hosts and incidents, below) |
| incidents | the incident log: open, record steps, close, search past ones |

From nixpkgs: `mcp-nixos` (NixOS packages and options), `mcp-grafana` (`--disable-write --disable-admin`, `GRAFANA_URL=https://grafana.gatica.one`, service-account token from sops `secrets/lugh.yaml`), `forgejo-mcp` (git.gatica.one as Hermes' own account), `context7-mcp` (current library docs — an Upstash service, so what's looked up leaves the house). Plus the vault tools over sockets (above).

## Building the Rust tools

Build one tool with `nix build .#agent-memory` and find its executable at `result/bin/memory`.
Replace `memory` with any active tool directory name. The flake prefix keeps package names distinct
while installed commands keep their original names.

Run `nix build --no-link .#checks.x86_64-linux.agent-tools` for the full set. Each Rust build runs
its Cargo tests. Cached packages reuse the tested build. CI picks up this check automatically.

The `web` agent-tool (`modules/features/agent-tools/web`) is kept as source but nothing builds or registers it; Hermes' web search is the built-in backend, set to tavily (`web.backend = "tavily"`, `TAVILY_API_KEY` from sops).

## Hosts and incidents

`modules/features/hermes/hermes-hosts.nix` lets Hermes diagnose and fix every host, within the approvals the owner set:

| Request | Who allows it |
|---|---|
| named checks, reading files under /etc and /var/lib (secrets redacted) | always runs |
| any other read-only command, as an unprivileged user | the decision model, else the owner |
| restarting or resetting a failed unit | the decision model, twice per unit per day; the owner for what keeps a host reachable or holds data (`agent-tools/hosts/src/policy.rs`) |
| a root command | the owner, always, unless the decision model denies it first |

The hosts tool runs as its own user, `hermes-hosts`, behind `/run/hermes-hosts/hosts.sock`. It alone holds the SSH key and writes the record of approvals and commands (the `hermes_hosts` database), so Hermes can't approve its own requests from its shell. On each host it signs in as `hermes-diag`, whose only command is `hermes-remote` (`modules/base/hermes-remote.nix`); NetBird's CosmosAgentSSH policy allows it.

The owner answers a request with `hermes-approve` on lugh (`hermes-approve` lists them, `hermes-approve 12`, `hermes-approve 12 deny`) or with the buttons the `hermes-telegram` bridge posts in their Telegram group. The bridge also gives each incident a topic, and carries no conversation. A request lapses after a day.

The incident log is the `incidents` PostgreSQL database, which Grafana can read too; a closed incident's summary goes into memory. Nothing opens an incident on its own yet: Hermes does when asked about a problem or when it finds one.

## Forgejo and the code profile

Hermes has its own Forgejo account (`hermes`), so the pull requests it opens are its own and main's protection can keep it off main. `forgejo-hermes-account` (oneshot) creates the account and a token with scopes `write:repository`, `write:issue`, `read:user`; the token lives at `/var/lib/hermes-forgejo/token`, directory 2750 `forgejo:hermes` so only Forgejo and Hermes read it. The account never signs in to Forgejo's web pages — only Pocket ID does — it works through its token. The owner adds the account to the Cosmos repo with Write.

`hermes-cosmos-clone` (oneshot, retries until the account is a collaborator) clones the repo over HTTPS as that account into `/var/lib/hermes/workspace/Cosmos`, commits as "Hermes" (`hermes@git.gatica.one`), unsigned, and loads the dev shell so the Git hooks install.

The `code` profile is a second Hermes profile served by the same gateway (Hermes multiplexes every profile in `profiles/`). Its `terminal.cwd` is the clone, which also makes it a trusted LSP workspace — nixd, rust-analyzer, ty and shellcheck check each edit. Checkpoints are enabled (`/rollback` from snapshots). The vault, figures, hosts and incidents MCP servers are disabled and the obsidian plugin removed (coding has no use for them). Delegation runs on the coder model at `http://127.0.0.1:8080/v1` (Ornith on lugh's B580, two at once). It shares memory (the provider), the Claude login and the MCP servers with the everyday profile; its skills, sessions and state are its own. The everyday profile hands it work through the code route (`research-routing`), and Desktop can open it directly. Workflow per the repo's AGENTS.md: branch `agent/<topic>`, PR against main, owner reviews and merges.

## Plugins

`settings.plugins.enabled`: `research-routing`, `hermes-vcc-engine`, `plan-mode`, `obsidian`, `design-skills`, `hermes_otel`, plus the memory provider and the Claude provider plugin.

- `hermes-vcc-engine` (danbiocchi) — compaction by VCC with no model call: the summary keeps commands, errors and files, each linked to its message, so main's slots stay free (a model-call summary used to spend minutes).
- `plan-mode` (100yenadmin) — Hermes explores read-only and writes a plan; its writes, terminal and MCP tools wait until the owner approves it.
- `research-routing` (in-repo, `kind: backend`) — research subagents on Claude sonnet, deep dives on opus, UI design on opus (with the design skills and the browser to look at its work), planning a Cosmos change on opus, coding subagents as the code profile.
- `hermes_otel` (briancaffey, patched so its dashboard tab imports from its own folder `nix-managed-hermes_otel`) — OpenTelemetry for every turn: traces to Tempo (OTLP HTTP `127.0.0.1:4318`), metrics to Prometheus (`127.0.0.1:9090` OTLP endpoint), content capture "preview" (1,200-character previews of prompts, replies and tool input/output, not whole conversations), logs off because Hermes' logs are already in Loki from the journal. Its Python needs come from Hermes' `otlp` `extraDependencyGroup` (the gRPC exporter and PyYAML dropped from its list).
- `obsidian` (obsidianmd/obsidian-skills) — only three skills: obsidian-markdown, obsidian-bases, json-canvas. The CLI skill needs the desktop app lugh doesn't run; Headless signs into the Obsidian account, and the vault's sync isn't Hermes' business; Defuddle and Knap install npm packages on first use.
- `design-skills` (in-repo `ui-design` skill + Anthropic's `frontend-design` as published) for the design subagents.

Skills the repo carries: none. Hermes' own skills live in its state dir (`${hermesHome}/skills`) and are changed only by Hermes or the owner. Activation unlocks copied bundled skills (`chmod u+w,g+w`) so Hermes can edit or patch them — the Nix store's read-only modes would otherwise block it, and the modes aren't part of the hash Hermes uses to spot user edits, so unlocking doesn't stop updates.

## Identity and operating files

`SOUL.md` (`modules/features/hermes/SOUL.md`) is identity and voice: plain and direct, the owner decides and changes things, the notes and campaigns are the owner's. `AGENTS.md` (`modules/features/hermes/AGENTS.md`) is how to work: tools, vaults, research, figures, pictures — identical to the workspace AGENTS.md Hermes loads as project context. Both are owned by the repo and deployed into Hermes' home; Hermes' own notes go in its skills and memory. Scheduled jobs: the gateway runs them (e.g. the nightly inbox-filing job behind the filing tool); the jobs themselves live in Hermes' state, not the repo.

## Dashboard and observability

`modules/features/hermes/hermes-dashboard.nix` puts a Grafana dashboard "Hermes" (uid `hermes`, tag `homelab`) on lugh, fed by hermes_otel's metrics in Prometheus and its turns in Tempo: stat panels (Turns, Model calls, Tokens, Tool calls, Approvals asked, Errors); a Models row (tokens per minute, calls by who made them, model call time, time to first token, tokens per turn, prompt-cache hit share); a Tools row (calls, slowest p95, failures); a "You and Hermes" row (approvals by decision, waiting-for-approval times, questions it asked); a "Behind the scenes" row (subagents by role/status, background jobs, failed model requests with retries, "Claude, at API prices" — Hermes' estimate of what Claude's calls would cost at API prices, showing how much of the subscription research uses — busy time, sessions by platform); a "Model server" row (llama-swap loaded models as a state timeline, requests waiting beside Hermes' first-token p95, Hermes' share of each model's work — the rest is Obsidian Copilot, Zed, the Gazette and the like); and a "Recent turns" table from Tempo where clicking a turn shows its tree of calls.

`monitor.units` includes `hermes-agent` and `hermes-backend`. The topology module renders the homelab map into Hermes' home (`homelab-map.md`), so it knows what runs where.

## Approvals and trust

The hosts and incidents servers are trusted, so Hermes doesn't ask on top of the hosts tool's own approvals.

The vault tools `notes` and `campaigns` are marked "untrusted", so Hermes asks the owner before every tool on them that isn't read-only; reading is free. Editing and moving ask first, since nothing in a vault has an undo. Nothing in a vault is deleted: to merge two notes, edit the one to keep so it holds both, then move the other to the vault's Archive folder.

## Voice and browser

Voice messages go to nabu's Whisper through Hermes' OpenAI-style transcription (model `transcription`, language `en`). Spoken replies come from nabu's speech model (Kokoro, voice `bf_emma`) rather than Hermes' default, which sends the text to Microsoft. `voice.client_direct = false` so Desktop goes through Hermes instead of calling the speech servers itself. The browser is nixpkgs' chromium — Hermes' own Chromium download can't run on NixOS.

## Secrets

Secrets live in sops. `secrets/common.yaml`: `hermes-desktop-token`, `tavily-api-key`, `netbird-api-token`. `secrets/lugh.yaml`: `grafana-mcp-token`, `hermes-dashboard-password`, `hermes-dashboard-secret`, `hermes-oidc-secret`, `pi-hosts-ssh-key` (the hosts tool's). The Telegram bridge's are in common.yaml: `telegram-bot-token`, `telegram-allowed-users`, `pi-telegram-chat`. The two named pi were made for the Pi agent this was first built for. Name the files and keys, never values.

## Deployment

The owner deploys, not agents: each host runs a commit from main. Changes to Hermes' settings or MCP servers also need `hermes-agent` and `hermes-backend` restarted on lugh. This document describes main as of 1abfae7.

## Where things live

Lugh imports `nixos.hermes` once. The feature files below contribute to that same module through import-tree.
Keep tool permissions beside the server they protect. The code profile inherits the merged settings and
restricts its own tools in `code-profile.nix`.

| Topic | Path |
|---|---|
| Gateway, backend, credentials and runtime packages | `modules/features/hermes.nix` |
| Models, delegation and voice | `modules/features/hermes/models.nix` |
| Plugins, memory provider, telemetry and plugin check | `modules/features/hermes/plugins.nix` |
| Profile settings and activation | `modules/features/hermes/code-profile.nix` |
| Repository clone, account and Forgejo MCP | `modules/features/hermes/forgejo.nix` |
| Monitoring, NixOS, Grafana and Context7 MCP | `modules/features/hermes/mcp.nix` |
| Vault sockets, permissions and tool filters | `modules/features/hermes/vaults.nix` |
| Dashboard | `modules/features/hermes/hermes-dashboard.nix` |
| Memory service | `modules/features/memory-store.nix`, `modules/features/agent-tools/memory` |
| Vaults and sync | `modules/features/notes.nix` |
| Identity and operating files | `modules/features/hermes/SOUL.md`, `modules/features/hermes/AGENTS.md` |
| Memory provider plugin | `modules/features/hermes/memory-plugin` |
| Research routing | `modules/features/hermes/research-routing` |
| Design skills | `modules/features/hermes/design-skills` |
| otel dashboard patch | `modules/features/hermes/otel-dashboard-import.patch` |
| Hosts, incidents, Telegram | `modules/features/hermes/hermes-hosts.nix`, `modules/base/hermes-remote.nix`, `modules/features/agent-tools/` (hosts, incidents, telegram, hermes-remote) |
| MCP tools | `modules/features/agent-tools/` (observe, netbird, figures, memory, notes), `modules/features/monitor.nix` (monitor) |
| nabu's models | `modules/hosts/nabu/llm.nix` |
| lugh's coder model | `modules/hosts/lugh/llm.nix` |
| Hermes Desktop | `modules/hosts/tenjin/system.nix`, `modules/hosts/brigid/system.nix` (`nixos.hermes-desktop`) |
| flake input | `flake.nix` (`hermes-agent`), pinned in `flake.lock` |