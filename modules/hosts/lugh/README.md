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
- **Hermes:** the homelab's agent, with its memory in PostgreSQL and tools for the notes vaults. It
  diagnoses every host and fixes what it may ([hermes-hosts.nix](../../features/hermes-hosts.nix)); the rest waits for
  the owner, who answers with `hermes-approve` or on Telegram
- **Apps:** Actual (budget), Miniflux (RSS), LanguageTool, Homebox, LubeLogger
- **Play:** Wolf game streaming on the B580, Foundry VTT, modded Minecraft, all over NetBird

**Backups:** every service's state goes to the NAS nightly. Metrics, logs, the cache and anything that can be downloaded
again are left out.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)
