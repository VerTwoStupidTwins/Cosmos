{ config, lib, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  # The NAS: an ASRock B550M Pro4 with a Ryzen 3 PRO 4350G and 64 GB, a 2 TB NVMe for the system, and an array of three
  # 14 TB drives behind two SATA SSDs (disko.nix). Named for the Mesopotamian goddess of grain stores and
  # record-keeping.
  cosmos.inventory.nisaba = {
    description = "B550M Pro4 (Ryzen 3 PRO 4350G, 64 GB), Intel Arc Pro B50 discrete GPU, 3× 14 TB + 2× 512 GB SSD array; NAS";
    monitoring = "always";
    station = true;
  };

  hosts.nisaba = nisaba: {
    imports = [
      nixos.pi-xe
      nixos.systemd-boot
      nixos.server
      nixos.watchdog
      nixos.cache-pull
      # Deployed from the desktops (rebuild-nisaba, deploy.nix), built on lugh.
      nixos.build-target
      nixos.observed
      nixos.monitor
      nixos.gpu-intel
      # The remote sensor check needs sensors on the system path to read xe package and VRAM temperatures.
      ({ pkgs, ... }: { environment.systemPackages = [ pkgs.lm_sensors ]; })
      nixos.media
      nixos.media-av1
      # The homelab's backups land here (backup-target), and nisaba backs up its own state to them like any host.
      nixos.backup-target
      nixos.knowledge-archive
      nixos.backup
    ];

    # The desktop bar's homelab overlay reads nisaba's monitor, including the /tank NAS array.
    monitor = {
      allowStation = true;
      extraDisks = [ "/tank" ];
    };

    # To itself nightly, from the NVMe to the array: every app's database and settings, and home. Not what's big and
    # comes back on its own (container images, unfinished downloads, transcodes, metrics). The media itself isn't
    # backed up: it can be downloaded again, and it's on the array already.
    backup = {
      paths = [
        "/var/lib"
        "/home"
      ];
      exclude = [
        "/var/lib/containers"
        "/var/lib/sabnzbd/incomplete"
        "/var/lib/jellyfin/transcodes"
        "/var/lib/media-metrics"
        "/var/lib/media-av1/work"
        "/var/lib/alloy"
      ];
    };

    nixpkgs.hostPlatform = "x86_64-linux";
    hardware.facter.reportPath = ./facter.json;
    system.stateVersion = "27.05";

    # disko marks every bcachefs as needed in early boot; the array isn't, and nofail only works later.
    fileSystems."/tank".neededForBoot = lib.mkForce false;

    # Unlocking: the TPM opens all six LUKS volumes on its own (enrolled after the install, PCR 7, like lugh). When it
    # won't (a firmware update changes PCR 7), the initrd answers SSH on port 2222 from the LAN: log in as root with
    # the owner's key and type the passphrase once; systemd tries it on every drive.
    boot.initrd = {
      availableKernelModules = [ "r8169" ]; # the onboard Realtek, for the network in the initrd
      systemd.network = {
        enable = true;
        networks."10-lan" = {
          matchConfig.Name = "en*";
          networkConfig.DHCP = "yes";
        };
      };
      network.ssh = {
        enable = true;
        port = 2222;
        # Not the real host key: this one sits unencrypted in the initrd on the ESP. Placed at install with
        # nixos-anywhere --extra-files.
        hostKeys = [ "/etc/ssh/initrd_ssh_host_ed25519_key" ];
        authorizedKeys = nisaba.config.users.users.twins.openssh.authorizedKeys.keys;
      };
      # Straight to the password prompt on login.
      systemd.users.root.shell = "/bin/systemd-tty-ask-password-agent";
    };
  };
}
