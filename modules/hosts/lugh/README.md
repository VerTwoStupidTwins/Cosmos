<p align="center"><img src="../../../assets/hosts/lugh/lugh.png" alt="Lugh" width="320"></p>

# lugh

The homelab's infrastructure server, named for the Irish god of many skills.

**Hardware:** AMD Ryzen 9 5900X, 128 GB, Intel Arc B580

## What it runs

- **Watching the homelab:** Prometheus, Loki, Pyroscope and Grafana, alerts to the phone through ntfy, internet monitoring, and the
  Rust monitor that feeds the desktop bar's homelab plate
- **Building:** builds for the other hosts and serves them from the Attic binary cache; installs new hosts over the
  network on demand (PXE, [`netboot.nix`](../../features/netboot.nix))
- **Core services:** Blocky DNS, Pocket ID (single sign-on), Forgejo (this repo's origin), the homepage
- **Hermes:** the homelab's agent, with its memory on Qdrant and tools for the notes vaults
- **The Pi agent** (being built, [pi-agent.nix](../../features/pi-agent.nix)): the homelab agent meant to replace Hermes, under the name Hermes once it does. So far its `pi` user, its incident log (the `incidents` database), and the hosts tool, its way onto every host with the approval ladder, which runs as `pi-hosts` and keeps approvals and a record of every command in `pi_hosts`. Approve its requests with `pi-approve`. The owner uses its CLI with `pi-lugh` from a desktop (zellij on lugh, as `pi`)
- **Apps:** Actual (budget), Miniflux (RSS), LanguageTool, Homebox, LubeLogger
- **Play:** Wolf game streaming on the B580, Foundry VTT, modded Minecraft, all over NetBird

**Backups:** every service's state goes to the NAS nightly. Metrics, logs, the cache and anything that can be downloaded
again are left out.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)
