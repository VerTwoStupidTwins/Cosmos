{ config, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  # A GMKtec NucBox G10 mini PC (Ryzen 5 3500U, 12 GB) on the desk at home: the desktop for running the homelab, writing
  # the D&D campaigns, and playing games streamed from lugh's Wolf with Moonlight. tenjin is the one that travels.
  hosts.brigid = {
    topology.self.hardware.info = "GMKtec NucBox G10 (Ryzen 5 3500U, 12 GB); home desktop";
    imports = [
      nixos.systemd-boot
      nixos.desktop
      nixos.niri
      nixos.build-client
      nixos.deploy
      nixos.cache-pull
      nixos.claude-code
      nixos.monitor-station
      nixos.netbird-api
      nixos.hermes-desktop
      nixos.observed
    ];

    nixpkgs.hostPlatform = "x86_64-linux";
    hardware.facter.reportPath = ./facter.json;
    system.stateVersion = "26.05";

    boot.initrd.services.lvm.enable = true;

    # Stays up so tenjin can deploy to it and lugh can watch it: screens off when idle, never suspended on its own.
    desktop.idleSuspend = false;
  };
}
