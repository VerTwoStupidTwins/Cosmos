{ config, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  # A Lenovo ThinkPad C13 Yoga Chromebook (Google "Morphius") with MrChromebox's UEFI firmware.
  # The main workstation; the touchscreen and stylus are for drawing and media work.
  cosmos.inventory.tenjin = {
    description = "ThinkPad C13 Yoga (convertible Chromebook); note-taking laptop";
    monitoring = "intermittent";
  };

  hosts.tenjin = {
    imports = [
      nixos.systemd-boot
      nixos.laptop
      nixos.convertible
      nixos.snapshots
      nixos.desktop
      nixos.niri
      nixos.build-client
      # Deployed from brigid too (rebuild-tenjin, deploy.nix): takes the builds and small unsigned paths it copies over.
      nixos.build-target
      nixos.deploy
      nixos.cache-push
      nixos.cache-pull
      nixos.coding-agents
      nixos.krita
      nixos.monitor-station
      nixos.netbird-api
      nixos.hermes-desktop
      nixos.observed
      nixos.backup
    ];

    # To nisaba daily: home, minus what's downloaded again (Flatpak apps, Steam) and the trash. A laptop isn't always on
    # at a set hour, so midday, and a missed day runs at the next boot or wake; lugh alerts after three days without one.
    backup = {
      paths = [ "/home/twins" ];
      exclude = [
        "/home/twins/.local/share/flatpak"
        "/home/twins/.local/share/Steam"
        "/home/twins/.local/share/Trash"
      ];
      schedule = "*-*-* 13:00:00";
      maxAge = 3 * 86400;
    };

    nixpkgs.hostPlatform = "x86_64-linux";
    hardware.facter.reportPath = ./facter.json;
    system.stateVersion = "26.05";

    boot.initrd.services.lvm.enable = true;
  };
}
