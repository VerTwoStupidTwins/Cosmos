{ config, lib, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  # The camera recorder: a Dell OptiPlex 3060 tower (Core i5-8500, 16 GB) with an RTX A2000 for Frigate's detection,
  # a 128 GB SSD for the system and a 4 TB IronWolf for the recordings (disko.nix). Named for the Japanese scarecrow
  # god who never moves from his field but sees everything that passes.
  hosts.kuebiko = {
    topology.self.hardware.info = "OptiPlex 3060 (i5-8500, 16 GB), RTX A2000, 4 TB IronWolf; camera recorder";
    imports = [
      nixos.systemd-boot
      nixos.server
      nixos.cache-pull
      # Deployed from the desktops (rebuild-kuebiko, deploy.nix), built on lugh.
      nixos.build-target
      nixos.gpu-nvidia
      nixos.observed
      nixos.monitor
      nixos.frigate
    ];

    # The desktop bar's homelab overlay reads kuebiko's monitor, including the recordings drive.
    monitor = {
      allowStation = true;
      extraDisks = [ "/var/lib/frigate/recordings" ];
    };

    gpu.nvidia.cudaCapabilities = [ "8.6" ]; # RTX A2000
    observed.nvidia = true;

    nixpkgs.hostPlatform = "x86_64-linux";
    hardware.facter.reportPath = ./facter.json;
    system.stateVersion = "27.05";

    # disko marks every bcachefs as needed in early boot; the recordings drive isn't, and nofail only works later.
    fileSystems =
      lib.genAttrs
        [
          "/var/lib/frigate/recordings"
          "/var/lib/frigate/clips"
          "/var/lib/frigate/exports"
        ]
        (_: {
          neededForBoot = lib.mkForce false;
        });
  };
}
