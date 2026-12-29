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
- **Hermes** runs in Pi Roam on loopback with Nabu as its model provider. See [the rollout guide](../../../docs/pi.md).
- **Apps:** Actual (budget), Miniflux (RSS), LanguageTool, Homebox, LubeLogger
- **Play:** Wolf game streaming on the B580, Foundry VTT, modded Minecraft, all over NetBird

**Backups:** every service's state goes to the NAS nightly. Metrics, logs, the cache and anything that can be downloaded
again are left out.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)

## Ignition trial

On a private NetBird client, open <https://ignition.gatica.one> and use the same URL
in Designer Launcher. Select **Ignition** (Standard) during commissioning, review the
license agreement, create the administrator and finish setup without a license key.
Reset the two-hour trial manually in the Gateway.

Under Network → Network Settings → Web Server, enable **Use Proxy Forwarded Headers** so the Gateway
recognizes HTTPS behind nginx. Keep the internal HTTP port at 8088. For local troubleshooting,
run `ssh -N -L 8088:127.0.0.1:8088 lugh` and visit <http://127.0.0.1:8088>.

The nightly backup includes `/var/lib/ignition`. Export a Gateway backup before upgrades.
Check startup with `journalctl -u podman-ignition -f`.

### Dedicated PostgreSQL

In the Gateway, add a PostgreSQL connection with URL `jdbc:postgresql://127.0.0.1:5432/ignition`
and username `ignition`. Read the generated password privately as root on lugh from
`/var/lib/ignition-db/ignition-password`. Save and verify that the connection is valid.
This loopback address belongs to the two containers. No database port is published on lugh.

The nightly backup includes the password and `/var/lib/ignition-db/ignition.dump`.
To recover into a freshly initialized empty database, stop the Gateway, restore the dump with
`sudo podman exec -i -u postgres ignition-db pg_restore -e -d ignition < ignition.dump`,
then update the Gateway connection with the newly generated password.
