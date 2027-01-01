{ config, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  # A GMKtec NucBox G10 mini PC (Ryzen 5 3500U, 12 GB) on the desk at home: the desktop for running the homelab, writing
  # the D&D campaigns, and playing games streamed from lugh's Wolf with Moonlight. tenjin is the one that travels.
  cosmos.inventory.brigid = {
    description = "GMKtec NucBox G10 (Ryzen 5 3500U, 12 GB); home desktop";
    monitoring = "intermittent";
  };

  hosts.brigid = {
    imports = [
      nixos.systemd-boot
      nixos.desktop
      nixos.niri
      nixos.ignition-designer
      nixos.knowledge-inbox
      nixos.build-client
      # Deployed from tenjin (rebuild-brigid, deploy.nix): takes the builds and small unsigned paths it copies over.
      nixos.build-target
      nixos.deploy
      nixos.cache-pull
      nixos.coding-agents
      nixos.monitor-station
      nixos.netbird-api
      nixos.observed
      nixos.backup
      # Blender and FreeCAD, sandboxed (cad.nix).
      nixos.cad
    ];

    # To nisaba nightly: home, minus what's downloaded again (Flatpak apps, Steam) and the trash. At the default 05:30,
    # since it no longer sleeps on idle; switched off, the run happens at the next boot, and lugh alerts after three
    # days without one.
    backup = {
      paths = [ "/home/twins" ];
      exclude = [
        "/home/twins/.local/share/flatpak"
        "/home/twins/.local/share/Steam"
        "/home/twins/.local/share/Trash"
      ];
      maxAge = 3 * 86400;
    };

    nixpkgs.hostPlatform = "x86_64-linux";
    hardware.facter.reportPath = ./facter.json;
    system.stateVersion = "26.05";

    boot.initrd.services.lvm.enable = true;

    # Stays up so tenjin can deploy to it and lugh can watch it: screens off when idle, never suspended on its own.
    desktop.idleSuspend = false;
  };
}
