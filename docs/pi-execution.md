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
Agent tools settings control what is advertised. The hook adds no model-facing tools.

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
| Hosts and remote executor | Preserve the accounts and forced command. Keep the hosts broker disconnected. | Start with the fixed `failed` check on one test host. |
| Observe and incidents | Keep monitoring separate. | Bound and redact reads before enabling any incident writes. |
| NetBird and Telegram | Preserve the owner approval path outside Pi. | Verify requester identity and replay handling before connecting notification tools. |
| Notes and figures | Retain indexers. Keep edits and artifact publishing separate. | Require a vault scope or workspace and test traversal denial. |
| Retired web tool | Leave out of the tool build. | Review external disclosure before adding a replacement. |

A worker hook is only active while its plugin is installed. It cannot sandbox an allowed shell,
mediate arbitrary network calls or survive plugin removal. Keep privileged operations behind
an independently enforcing broker. The service already runs as `pi-roam`, with write access to
its own state and network access to loopback and Nabu. Service-local diagnostics are best effort.

## Remote broker design

The Rust hosts tool currently combines immediate checks and file reads with model decisions,
owner approvals and privileged commands. Do not expose that entire interface as the first adapter.
Keep the SSH credential with `hermes-hosts`. The remote forced command uses `hermes-diag` to reach
the root socket. Ordinary checks run as `hermes-run`. The remote executor trusts the broker to
have authorized the operation, so granting the broker key to Pi would defeat that separation.

Start with a request containing an inventory host and a single named check. Validate the host
and arguments again inside the broker, reject additional fields and return bounded redacted
output. For future mutations, bind a single-use owner decision to the verified requester, tool,
target, normalized arguments and expiry. Park the request while waiting. Recheck on resume and
consume the authorization atomically before dispatch. After an ambiguous failure, inspect the
recorded outcome before retrying. Never use an in-prompt confirmation as authorization.

## Verification

Run `nix build --no-link .#checks.x86_64-linux.pi-execution` or `nix run .#pi-smoke`.
The check loads the shipped worker registration and uses Pi's real Durable scheduler with a
synthetic model and inert tools. It exercises the decision and result hooks for direct calls,
nested dispatch, unknown tools, lookalike names and missing or invalid modes. It never opens a
terminal or contacts a remote host. Live journal delivery and effective place settings require
a separate check after deployment.
