# NetBird management

Edit [the declaration](../modules/netbird-policies.nix) alongside the service and firewall rules.
The network coverage check compares those declarations offline. The planner compares the candidate
declaration to the live account using the existing auditor token. Neither step applies changes.

## Preview a checkout

On a desktop with the auditor secret, run these commands in the checkout being reviewed.

```sh
nix build --no-link -L .#checks.x86_64-linux.network-coverage .#checks.x86_64-linux.netbird-management
nix run .#netbird-plan
```

The installed `netbird-plan` and MCP tools use the declaration deployed on their own host.
Desktops and Hermes share three read-only tools under server `netbird`.

- `validate` checks the management scope offline.
- `plan` shows individual changes, their fingerprints and blocked resources.
- `access` with view `drift` compares the whole account, including unmanaged entries.

Treat the preview as private. It can include live device names. Keep it out of Git and public CI logs.

## Telegram approvals on lugh

After merging, rebuild lugh and restart `hermes-agent`, `hermes-backend` and `hermes-telegram` to pick up
the socket group and new MCP settings. The existing Telegram bot and NetBird credentials are sufficient.
Check `systemctl status netbird-approval hermes-telegram` before trying an approval.

1. Ask Hermes for a NetBird plan. Review the proposed change and resolve any blocked resources first.
2. Ask for one change from the deployed plan. Hermes submits its fingerprint with `request_apply` and waits.
3. Check the independently generated preview in the private Approvals topic. Only the configured owner
   in that chat can answer. Approving authorizes one immediate write. Deny a request to test delivery
   without applying it. The four-minute window starts when the writer prepares the preview.
4. The writer checks live state again, applies the matching change once, then reads back the result.
   Telegram and Hermes report the outcome. If interrupted or unconfirmed, check live drift before retrying.
   A pending request can still be approved if the chat with Hermes disconnects. Deny it or let it expire.

Only one request can be active, with a one-minute cooldown. Restarting the writer invalidates pending
buttons. Avoid simultaneous CLI and Telegram changes. Oversized previews require the local command.
The bridge authenticates the sender and checks the topic, message, text and request ID. Linux socket
credentials distinguish the requesting Hermes account from the Telegram bridge. Only the isolated writer
receives the manager credential from systemd. The desktop MCP servers cannot request a write.

Set `netbirdManagement.telegram = false;` and rebuild to keep only local approvals. Disable both
management options to return to previews alone.

## Scope

The initial managed groups are CosmosNas and CosmosNvr. The initial managed policies are
CosmosMediaProxy and CosmosNvrProxy. Management is opt-in with `managed = true;` per entry.
Only owner-controlled Cosmos groups with explicit, nonempty membership and simple one-way TCP or UDP
allow rules with explicit ports qualify. No delete operation exists. Removing an entry or turning off
management leaves the live object alone. A membership replacement can remove peers or change access
through several policies. Review the full affected policy list.

Resolve ambiguous peer names, address changes, resource-bearing groups, external references and
unsupported rule settings in the dashboard. A policy waits for its groups to match. Review group
changes separately and rerun the planner before applying a dependent policy. The manager uses
[NetBird groups](https://docs.netbird.io/api/resources/groups) and
[policies](https://docs.netbird.io/api/resources/policies) with resource IDs resolved at runtime.

## Enable owner-approved writes on lugh

Lugh enables the writer and Telegram bridge. For a fresh installation, keep CosmosAuditor read-only.

1. Create a separate service user and token in NetBird. Check the
   [role permissions](https://docs.netbird.io/manage/team/user-roles) for Access Control and read access
   to peers. Network Admin also grants powers beyond this tool. Never pass this token to an agent.
2. Add the token as `netbird-manager-token` in `secrets/lugh.yaml` with sops. Root owns the file and systemd delivers a private copy to the writer.
3. Set `netbirdManagement.enable = true;` inside `hosts.lugh`, review and merge, then rebuild lugh.
   For Telegram also enable `netbirdManagement.telegram` and follow the restart steps above.
4. Run the installed `netbird-plan` on lugh as root. Check the deployed declaration and the full drift
   view. For one approved change, run `sudo /run/current-system/sw/bin/netbird-apply FINGERPRINT` from
   an owner terminal on lugh. The command displays a fresh preview and asks for the resource name.
   Never run a writer from an unreviewed checkout as root.

The local command expires after five minutes. The writer rereads live state before sending one request and
checks the result afterwards. NetBird reads and writes are separate requests, so avoid concurrent edits.
If verification or a request fails, inspect live state and generate another plan before retrying.
To undo a change, review the previous declaration and plan the reverse update. Newly created objects
require manual removal. To disable writes, revoke the token and turn off the option before removing its secret.
