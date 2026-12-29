{ config, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  # The homelab's infrastructure server: it watches every host (metrics, logs, dashboards, alerts to the phone through
  # ntfy), runs the homelab's agent (Pi Roam), and builds for the others and keeps
  # their builds in the binary cache. For play: game streaming from the B580 (Wolf) and Foundry VTT, with modded
  # Minecraft servers to come, all over NetBird.
  cosmos.inventory.lugh = {
    description = "AMD Ryzen 9 5900X, 128 GB, Arc B580; infrastructure server";
    monitoring = "always";
    station = true;
  };

  hosts.lugh = {
    # Only the owner can apply a plan on lugh. Pi receives neither NetBird credential.
    netbirdManagement.enable = true;
    # Only the independent diagnostics broker needs the retained SSH credential.
    users.groups.hermes-hosts = { };
    users.users.hermes-hosts = {
      isSystemUser = true;
      group = "hermes-hosts";
    };
    sops.secrets.hermes-hosts-ssh-key = {
      sopsFile = ../../../secrets/lugh.yaml;
      key = "pi-hosts-ssh-key";
      owner = "hermes-hosts";
      mode = "0400";
    };

    imports = [
      nixos.pi-xe
      nixos.systemd-boot
      nixos.server
      nixos.watchdog
      nixos.builder
      nixos.binary-cache
      nixos.dns
      nixos.identity
      nixos.homepage
      nixos.forgejo
      nixos.foundry
      nixos.wolf
      nixos.romm
      nixos.notes
      nixos.cache-push
      # Its own cache too: a build nh's cleanup collected comes back as a download, not a rebuild.
      nixos.cache-pull
      nixos.monitor
      nixos.web
      nixos.ntfy
      nixos.pi-roam
      nixos.pi-broker
      nixos.pi-history
      nixos.netbird-writer
      nixos.memory-store
      nixos.knowledge-server
      nixos.media-sites
      nixos.frigate-site
      nixos.budget
      nixos.rss
      nixos.gazette
      nixos.languagetool
      nixos.homebox
      nixos.ignition
      nixos.garage
      nixos.minecraft
      nixos.observability
      nixos.model-metrics
      nixos.internet-monitor
      nixos.observed
      nixos.backup
      nixos.netboot
    ];

    # To nisaba nightly: every service's state, minus what's big and can be had again (metrics, logs, the binary
    # cache, container images, LanguageTool's n-grams) and Nextcloud's leftovers (it moved to the NAS). Minecraft goes
    # as its nightly archive, not the live world. PostgreSQL goes as a dump (backup.nix). RomM's ROMs go too: big, but
    # gathered by hand, and they change little from night to night.
    backup = {
      paths = [
        "/var/lib"
        "/home"
        "/games/minecraft-backups/latest.tar.zst"
        "/games/romm"
      ];
      exclude = [
        "/var/lib/prometheus2"
        "/var/lib/loki"
        "/var/lib/tempo"
        "/var/lib/private/tempo"
        "/var/lib/atticd"
        "/var/lib/private/atticd"
        "/var/lib/containers"
        "/var/lib/languagetool-ngrams"
        "/var/lib/nextcloud"
        "/var/lib/redis-nextcloud"
        "/var/lib/machines"
        "/var/lib/portables"
        "/var/lib/systemd/coredump"
        "/games/romm/cache"
      ];
    };

    # Games installed through Wolf (Steam's library and the like) go in the games subvolume, not the system's.
    wolf.stateDir = "/games/wolf";

    # The tabletop vault (D&D campaigns), beside the main notes vault.
    notes.extraVaults = [ "campaigns" ];

    # The desktop bar's homelab plate reads lugh's monitor.
    monitor.allowStation = true;

    # Machine checks and memory/PCIe errors kept in rasdaemon's database (ras-mc-ctl --summary / --errors), not
    # only in the journal: a stray MCE on 2026-12-02 left nothing but kernel lines to go on.
    hardware.rasdaemon.enable = true;

    nixpkgs.hostPlatform = "x86_64-linux";
    hardware.facter.reportPath = ./facter.json;

    # PXE installs of new hosts on the LAN, on demand (netboot.nix).
    netboot.interface = "enp4s0";
    system.stateVersion = "26.05";
  };
}
