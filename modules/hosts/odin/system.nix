# modules/hosts/odin/system.nix
# An ASUS Zenbook 14 (UX3402ZA: i5-1240P, 8 GB, 1 TB): the main laptop from 2026-12, taking over from tenjin, which
# stays as the note-taking laptop with the pen.
{ config, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  cosmos.inventory.odin = {
    description = "ASUS Zenbook 14 UX3402ZA (i5-1240P, 8 GB); main laptop";
    monitoring = "intermittent";
  };

  hosts.odin =
    { pkgs, ... }:
    {
      imports = [
        nixos.systemd-boot
        nixos.laptop
        nixos.desktop
        nixos.niri
        nixos.ignition-designer
        nixos.build-client
        # Deployed from tenjin and brigid too (rebuild-odin, deploy.nix): takes the builds and small unsigned paths they
        # copy over.
        nixos.build-target
        nixos.deploy
        nixos.cache-pull
        nixos.coding-agents
        nixos.knowledge-client
        nixos.monitor-station
        nixos.netbird-api
        nixos.observed
        nixos.backup
      ];

      # To nisaba daily: home, minus what's downloaded again (Flatpak apps, Steam) and the trash. A laptop isn't always on
      # at a set hour, so midday, as on tenjin, and a missed day runs at the next boot or wake; lugh alerts after three
      # days without one.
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
      system.stateVersion = "26.11";

      boot.initrd.services.lvm.enable = true;

      # Intel Iris Xe (Alder Lake) VA-API / Quick Sync for hardware video decode and wf-recorder H.264 encode.
      hardware.graphics.extraPackages = [
        pkgs.intel-media-driver
        pkgs.vpl-gpu-rt
      ];
    };
}
