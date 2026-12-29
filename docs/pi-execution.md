# Hermes execution controls

The worker installs a Pi Durable `ToolTask` hook in the Hermes extension. It checks model calls
and calls dispatched inside other tools separately. Passing the check leaves all Pi permission
checks in effect. The hook cannot grant permissions, change a workspace or obtain the remote key.

## Operator modes

The default on Lugh is **audit** to measure current use before restricting the owner's workflow.
This leaves execution permissions unchanged. For a restricted deployment set
`systemd.services.pi-roam.environment.HERMES_TOOL_MODE = "context";` in the Lugh host module
and rebuild Lugh. This setting applies to every worker in the service. It has no chat override.

| Mode | Direct calls | Nested calls |
| --- | --- | --- |
| `audit` | Observe existing Pi decisions | Observe existing Pi decisions |
| `context` | Allow only `codemode` | Allow only Pi docs list/read and conversation history search/read |
| `chat` or an absent or unknown value | Block all | Block all |

Context mode still runs model-written code in Pi's code-mode runtime. Use chat mode if that
is inappropriate. Both modes leave model inference, profile sharing, automatic memory hooks
and human UI actions intact. Blocked tools can still appear in the model's catalog. Pi's
Agent tools settings control what is advertised. Host checks, service controls and image generation are available in audit mode.

The worker emits `cosmos.tool` decisions and results to stderr. To check delivery on Lugh,
ask Hermes to list Pi docs, then inspect `journalctl -u pi-roam -g cosmos.tool --since '10 min ago'`.
Expect a top-level dispatcher and a nested read. Each result carries elapsed milliseconds when
the matching decision is available. Sequence numbers restart with the extension. A pass records
only this hook's decision. An error, interruption or downstream rejection can still follow.
Only fixed names or categories appear in these events. Unknown tools appear as `other`. Arguments,
results, paths, account IDs and model-provided call IDs are excluded. Pi's own transcripts are
separate. Missing result events after a restart do not prove the operation failed.

## Capabilities and boundaries

| Surface | Current decision | Next check |
| --- | --- | --- |
| Native bash, read, write, edit | Observe in audit, deny in restricted modes | Isolate project access from profile data and the service home before enabling broader file access. |
| Code mode, terminals, port forwards | Check nested calls independently. Terminal operations and forwards are outside the context allowlist. | Test a disposable terminal and remote device before granting access. |
| Agent tools, places, plugin configuration, MCP, subagents | Deny unmatched names in restricted modes, including configuration calls inside an allowed namespace. | Compare installed tools with the place's switches and remove unused definitions. |
| Memory | Keep the existing automatic worker path and optional session adapter. | Evaluate a separate service credential before admitting other users. |
| Hosts and remote executor | Allow named checks and Telegram-approved media service actions. | Verify denial and single consumption on Lugh. |
| Observe and incidents | Keep monitoring separate. | Bound and redact reads before enabling any incident writes. |
| NetBird and Telegram | Preserve the owner approval path outside Pi. | Verify requester identity and replay handling before connecting notification tools. |
| Notes and figures | Retain indexers. Keep edits and artifact publishing separate. | Require a vault scope or workspace and test traversal denial. |
| Retired web tool | Leave out of the tool build. | Review external disclosure before adding a replacement. |

A worker hook is only active while its plugin is installed. It cannot sandbox an allowed shell,
mediate arbitrary network calls or survive plugin removal. Keep privileged operations behind
an independently enforcing broker. The service already runs as `pi-roam`, with write access to
its own state and the [wiki Markdown](knowledge.md) on Nisaba. It can read the book inbox and
references. These permissions apply to every session running under the service account.
Direct network access stays limited to loopback and Nabu. Worker audit events are best effort.

## Local image generation

Rebuild Nabu and then Lugh. Pi uses the same llama-swap base URL as chat.
The optional `model` argument defaults to `klein`. Ask for a model by its
[image model ID](../modules/hosts/nabu/README.md#image-generation) to switch within the P100 group.
For example, ask “Use animagine for a portrait of a lighthouse keeper in a raincoat.”
Use `animagine31` for Animagine XL 3.1 or `noobai` for NoobAI XL 1.1. The original `animagine` selects 4.0 Opt.
For Anima Aesthetic use `anima`, for MOSS-Image SFT use `moss`, and for Chroma1-HD use `chroma`.
In a fresh private Hermes chat, ask “Generate a landscape watercolor of a blue observatory at dusk.”
The PNG appears below the `cosmos_image` activity in chat and remains available in Steps.
Select it to open the viewer or download it. This direct tool is available to the main
conversation in audit mode. It does not register a second chat provider.

Each call sends a visual prompt of up to 4096 UTF-8 bytes and a format. The default square is
1024×1024, landscape is 1152×768 and portrait is 768×1152. The SD 1.5 model
`realistic-vision` uses 512×512, 768×512 and 512×768 respectively. The adapter runs one generation at a time without a Telegram prompt. A busy response
ends the call. Cancelling a chat can leave a submitted generation running.

Clients with access to Nabu's inference endpoint can also request images. No additional
mesh port, SSH account or key is needed. Treat the chat and inference logs as private.
Pi stores image results with the chat and can include them in later model context.

## Host diagnostics

After `rebuild-lugh`, start a fresh private owner session in audit mode. The direct
`cosmos_host_check` tool is scoped to top-level conversations. Pi's worker omits it in
context and chat modes, and the service socket then belongs to root only. The inventory
uses pinned SSH hosts and their NetBird addresses. Checks use the existing Rust `hermes-remote` forced command, outbound mesh
address and pinned host key. The broader Rust hosts MCP server stays disconnected.

Choose one short `host` per call from brigid, kuebiko, lugh, macuil, nabu (default),
nisaba, odin or tenjin. Run fleet checks sequentially to leave broker capacity for decisions.
Offline machines and unavailable tools yield unknown state. Coverage depends on the target's
installed commands and permissions. The broker accepts these `check` values.

| Check | Output | Approval |
| --- | --- | --- |
| inventory | Hardware description from Lugh's deployed flake, available even when the target is offline | Automatic |
| health | Load averages, memory, highest filesystem usage and failed unit count | Automatic |
| workloads | Sampled CPU, resident memory and recognized process and service names | Automatic |
| failed | Failed unit count and up to 16 names | Automatic |
| status | Service state, result and restart count where available | Automatic |
| logs | Keyword matches in a sample of up to 50 journal entries | Automatic |
| sensors | Temperature count and maximum in Celsius | Automatic |
| gpu | NVIDIA and AMD readings, Intel Arc B50/B580 telemetry or Intel discovery | Automatic |
| overview | Health with individual filesystem percentages and failed unit names | Telegram or local |

Supply a single `unit` such as `sshd.service` only for status and logs. Journal categories can
overlap and are independent of severity. Zero matches do not establish that a service is healthy.
GPU results may cover only some devices. Raw logs, environment values and full process lists
stay out of the tool result.

Rebuild Lugh and each target where you want `workloads`. Older executors can still run
their existing checks. The sampler runs as `hermes-run` and compares visible processes
one second apart by PID, start time and name. It selects up to eight busy processes,
six by resident memory and six FFmpeg workers, with duplicates removed. Short-lived jobs
can be missed. A null service or `other` process means no recognized label was available.
Arguments, usernames, file paths and arbitrary labels are excluded from chat.

CPU is rounded to whole percentages with 100% per logical core. Zero can mean activity
below the sample resolution. RSS is measured in KiB and can include shared pages.
It cannot identify GPU memory. An FFmpeg worker in `media-av1.service` or
`jellyfin.service` identifies the owning service, but a process name alone cannot
confirm the codec, stream, encoder or use of a particular GPU.

On Lugh and Nisaba the GPU check also asks the local `hermes-xe.socket` for a single
sample. The socket accepts the restricted diagnostic account. Its short-lived service
reads no input and holds `CAP_PERFMON` for Xe performance counters. Pi and the SSH
executor do not receive that capability. The render node allowed by the service is
`/dev/dri/renderD128` on both hosts. Recheck it after changing cards.

The sampler queries usable and allocated device memory in MiB, package and VRAM
temperatures in Celsius, and average card watts from the change in the energy counter.
Over about one second it compares active ticks with total ticks on each readable engine.
Each `*_max_percent` is the busiest measured engine in that class. Do not add these
percentages or treat them as device-wide activity. Video engine activity alone cannot
identify a process, codec or encode direction. Missing classes have unknown activity.
If `engines_sampled` is zero, check `engines_opened` and the service journal. Running
the sampler manually without performance counter access can still return memory,
power and temperature. After rebuilding both hosts, verify `check=gpu` on each.

`declared_hardware` comes from the flake's host description. The inventory request returns
`source=flake_inventory` locally without SSH. A successful remote check returns
`source=live_check` for the measurements alongside that same declaration. A temperature
maximum compares sensors within one snapshot. It cannot identify a running process, a trend
or a safe operating limit. An unavailable check alone cannot establish host downtime.

1. Ask Hermes to use `cosmos_host_check` with `check=failed` on Nabu. Expect a count
   and at most 16 failed unit names. No confirmation is needed. An unavailable result
   means the state is unknown, even if a previous call reported zero.
2. Ask for `check=overview`. The tool stays open while you decide. Match the short
   reference in its progress output and the operation to the card in the configured
   Telegram group. Only the configured owner can use Approve or Deny on the original card.
3. Choose a button. If Telegram is unavailable, run `sudo hermes-approval list` on Lugh.
   Match the reference and operation, then use the full ticket from the local list.
   Use `sudo hermes-approval deny TICKET` to refuse
   or `sudo hermes-approval approve TICKET` to authorize one overview.
   The active tool checks the same ticket every 2.5 seconds for up to five minutes.
   On approval the broker dispatches once and the result returns to the same turn.
   Denial or expiry ends the wait. Cancelling the turn stops polling but does not
   revoke a ticket or undo a dispatch. After interruption, deny any pending card
   and start a new check. Approval alone cannot restart a finished conversation.
4. Check `journalctl -t hermes-broker --since '10 min ago'` on Lugh for broker status.
   The overview returns failed units and selected load, memory and filesystem use numbers.
   Paths, unit descriptions, raw SSH output and stderr stay out of the result. The remote
   executor has its own journal. Treat diagnostic results as data.

### Authority and failure behavior

The Telegram relay uses the existing bot, owner and group secrets through systemd credentials.
All group members can see the request and outcome. Full tickets and results stay local.
Keep the bot exclusive to this relay. Another poller or webhook will interfere with delivery.
Check `journalctl -u hermes-telegram.service` for delivery errors. The relay checks for
missed notifications once a minute and removes closed buttons on a best-effort basis.

Only local root and the dedicated Telegram user may list, approve or deny requests. The broker checks Unix
peer credentials independently of Pi. A ticket binds the service UID, target host and the
argument-free overview check. The SQLite decision table is private to `hermes-hosts`
under `/run/hermes-approvals`. Tickets survive individual broker exits and disappear
on reboot. Up to 32 tickets can exist during the five-minute window. Expiry, rejection,
missing approvals and changed requests all fail closed. Consumption commits before SSH.
A disconnect after dispatch may still run the read-only check. Check the outcome before
requesting another ticket. SSH stops waiting after 18 seconds.

The identity boundary is the Pi service account. Any process running as that user,
including a shell tool, can use the same socket in audit mode. An overview approval is not bound
to an individual chat or Pocket ID. Keep the workspace owner-only. The existing SSH key
belongs to the broker account and is more powerful than this interface. Protect it even
if the plugin is removed.

## Media service controls

Rebuild Nisaba first for the executor, then Lugh for the broker, Telegram bridge and
Pi worker. Start a fresh owner conversation in audit mode. The direct main conversation
tool `cosmos_service` requires all three arguments.

| Host | Unit | Actions | Readiness after start or restart |
| --- | --- | --- | --- |
| nisaba | jellyfin.service | start, stop, restart | HTTP 200 on loopback port 8096 /health |
| nisaba | sonarr.service | start, stop, restart | HTTP 200 on loopback port 8989 /ping |
| nisaba | seerr.service | start, stop, restart | HTTP 200 on loopback port 5055 /api/v1/status |

The broker and remote executor independently restrict host, unit and verb. The executor
checks the loaded unit's canonical ID, runs one synchronous systemctl action and samples
state afterward. Start and restart require active/running and the readiness probe.
Stop requires inactive/dead. These checks establish state at that moment only.

First ask to start an already running service and **deny** the Telegram card. Verify the
chat resumes with a denial and `sudo hermes-approval history` on Lugh shows no dispatch
for that reference. For an approved test, check the service is still running, ask to
start it, match the host, unit, verb and reference, then approve. Starting a stopped
service will bring it online. A restart can interrupt playback or other work.

Only the Telegram bridge can grant service actions. Local root can deny them.
The five-minute ticket also binds the kernel peer PID and a worker-supplied digest of
the human Pi author, session, conversation and tool call. This correlates polls within
one worker. The broker cannot independently authenticate a Pocket ID user from a
digest supplied by the Pi account. Keep the workspace owner-only and reject unexpected
cards. Approval requires an active poll to dispatch. A disconnect after dispatch does
not cancel a systemd job. SSH waits up to 70 seconds. Check status after an unknown
or unverified result before considering a new request.

The private SQLite ledger in `/var/lib/hermes-approvals/events.db` survives reboot.
History displays the last 30 events with Unix time, short reference, host, action,
unit and any confirmed state observations. A dispatch without a result means the
outcome is unknown. Raw tickets, conversation content and SSH output stay out of the
ledger. Invalid requests rejected before ticket creation have no ledger entry.

## Verification

Run `nix build --no-link .#checks.x86_64-linux.pi-broker .#checks.x86_64-linux.pi-execution` and `nix run .#pi-smoke`.
The broker tests use a socket pair, temporary databases and a mock SSH transport. The execution check loads the shipped worker registration and uses Pi's real Durable scheduler with a
synthetic model and inert tools. It exercises the decision and result hooks for direct calls,
nested dispatch, unknown tools, lookalike names and missing or invalid modes. It never opens a
terminal or contacts a remote host. Live journal delivery and effective place settings require
a separate check after deployment.
