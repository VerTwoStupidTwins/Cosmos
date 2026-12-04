{ inputs, lib, ... }:
let
  mountOptions = [ "noatime" ];
  # By SATA/PCI port, not serial (the by-id names carry it, and the repo is public), nor sdX (the order changes).
  # The chipset has one HDD; the ASMedia ASM1166 card has the rest. The bus numbers shift when a card goes in the x16
  # slot (all +4 with the Arc Pro B50), so these are only for formatting: the running system finds each drive by its
  # partition label (disk-<name>-luks).
  nvme = "/dev/disk/by-path/pci-0000:09:00.0-nvme-1"; # Team TM8FP6 2 TB
  ssds = {
    ssd-a = "/dev/disk/by-path/pci-0000:07:00.0-ata-3"; # Team T253 512 GB
    ssd-b = "/dev/disk/by-path/pci-0000:07:00.0-ata-5"; # Team T253 512 GB
  };
  hdds = {
    hdd-a = "/dev/disk/by-path/pci-0000:05:00.1-ata-2"; # Seagate Exos X16 14 TB
    hdd-b = "/dev/disk/by-path/pci-0000:07:00.0-ata-4"; # Seagate Exos X16 14 TB
    hdd-c = "/dev/disk/by-path/pci-0000:07:00.0-ata-6"; # Seagate Exos X16 14 TB
  };

  # The passphrase at format time only, handed over by nixos-anywhere --disk-encryption-keys (never in the store).
  passwordFile = "/tmp/disk.key";
  luksSettings = {
    allowDiscards = true;
    bypassWorkqueues = true;
    crypttabExtraOpts = [ "tpm2-device=auto" ];
  };

  # One array member: the whole drive as a LUKS volume holding a bcachefs device labelled by its tier.
  member = tier: name: device: {
    type = "disk";
    inherit device;
    content = {
      type = "gpt";
      partitions.luks = {
        size = "100%";
        content = {
          type = "luks";
          name = "crypt-${name}";
          inherit passwordFile;
          # Unlocked after boot from the key file (crypttab below), not in the initrd.
          initrdUnlock = false;
          content = {
            type = "bcachefs";
            filesystem = "tank";
            label = "${tier}.${name}";
            # --force: the format wipes old signatures (hestia's mdraid) instead of asking.
            extraFormatArgs = [ "--force" ] ++ lib.optional (tier == "ssd") "--discard";
          };
        };
      };
    };
  };

  # The array waits for every member before mounting, not just the first that appears.
  tankOptions =
    mountOptions
    ++ [ "nofail" ]
    ++ map (name: "x-systemd.requires=/dev/mapper/crypt-${name}") (builtins.attrNames (ssds // hdds));

  # The array drives' key, on the encrypted root. Added to each drive as a second LUKS key after the install (the
  # passphrase stays as the first):
  #   dd if=/dev/urandom of=/etc/secrets/tank.key bs=64 count=1; chmod 400 /etc/secrets/tank.key
  #   cryptsetup luksAddKey <drive> /etc/secrets/tank.key
  tankKey = "/etc/secrets/tank.key";
in
{
  hosts.nisaba =
    { pkgs, ... }:
    {
      imports = [ inputs.disko.nixosModules.disko ];

      # The hard drives spin down after 30 idle minutes. hd-idle watches their I/O counters (reading them doesn't wake a
      # drive) and sends ATA STANDBY. What still wakes them: cold reads, bcachefs moving fresh writes down from the SSDs
      # (every drive at once: erasure-coded stripes span all three), scrubs. The SMART exporter skips drives in standby
      # (its default --smartctl.powermode-check=standby), and the SSDs and NVMe are left alone (-i 0).
      systemd.services.hd-idle = {
        description = "Spin down idle hard drives";
        wantedBy = [ "multi-user.target" ];
        # Each drive by its partition label, resolved to its disk (sdX) at start, after the array is unlocked.
        after = map (
          name: "systemd-cryptsetup@crypt\\x2d${lib.replaceStrings [ "-" ] [ "\\x2d" ] name}.service"
        ) (builtins.attrNames hdds);
        path = [ pkgs.util-linux ];
        script = ''
          args=(-i 0)
          for name in ${lib.concatStringsSep " " (builtins.attrNames hdds)}; do
            disk=$(lsblk -ndo PKNAME /dev/disk/by-partlabel/disk-$name-luks)
            args+=(-a "$disk" -i 1800 -c ata)
          done
          exec ${pkgs.hd-idle}/bin/hd-idle "''${args[@]}"
        '';
        serviceConfig.Restart = "on-failure";
      };

      # The array drives unlock once the system is up, from the key on the encrypted root: in the initrd, nofail drives
      # still unlocking when it hands over to the system are stopped (ssd-a was, on the first boot), and without nofail a
      # dead drive would hold up the boot. nofail here: a missing drive leaves /tank unmounted, not the boot stuck.
      environment.etc.crypttab.text = lib.concatMapStrings (
        name:
        "crypt-${name} /dev/disk/by-partlabel/disk-${name}-luks ${tankKey} nofail,discard,no-read-workqueue,no-write-workqueue\n"
      ) (builtins.attrNames (ssds // hdds));

      # Two bcachefs filesystems, every drive its own LUKS volume with the same passphrase. The TPM unlocks the NVMe at
      # boot (or the passphrase over SSH into the initrd, system.nix); the array drives follow with tankKey.
      #
      # - root: the NVMe alone: the system, home and services' state (/var/lib). No mirror: nisaba is rebuilt from the
      #   flake in minutes, and the state is backed up.
      # - tank: the array. The three 14 TB drives hold the data with erasure coding (2 copies' worth of safety at 1.5x
      #   the space: ~28 TB, survives one dead drive). The two SATA SSDs take metadata (one copy on each), every write,
      #   and a cache of what's read, so the hard drives only wake for cold reads and the background moves down to them.
      disko.devices = {
        disk = {
          nvme = {
            type = "disk";
            device = nvme;
            content = {
              type = "gpt";
              partitions = {
                ESP = {
                  size = "5G";
                  type = "EF00";
                  content = {
                    type = "filesystem";
                    format = "vfat";
                    mountpoint = "/boot";
                    mountOptions = [ "umask=0077" ];
                  };
                };

                luks = {
                  size = "100%";
                  content = {
                    type = "luks";
                    name = "cryptroot";
                    inherit passwordFile;
                    settings = luksSettings;
                    content = {
                      type = "bcachefs";
                      filesystem = "root";
                      label = "main.cryptroot";
                      extraFormatArgs = [
                        "--discard"
                        "--force"
                      ];
                    };
                  };
                };
              };
            };
          };
        }
        // lib.mapAttrs (member "ssd") ssds
        // lib.mapAttrs (member "hdd") hdds;

        bcachefs_filesystems = {
          root = {
            type = "bcachefs_filesystem";
            # As on lugh: lz4 on write, recompressed with zstd in the background.
            extraFormatArgs = [
              "--compression=lz4"
              "--background_compression=zstd"
            ];
            subvolumes = {
              "subvolumes/root" = {
                mountpoint = "/";
                inherit mountOptions;
              };
              "subvolumes/home" = {
                mountpoint = "/home";
                inherit mountOptions;
              };
              "subvolumes/nix" = {
                mountpoint = "/nix";
                inherit mountOptions;
              };
              "subvolumes/state" = {
                mountpoint = "/var/lib";
                inherit mountOptions;
              };
            };
          };

          tank = {
            type = "bcachefs_filesystem";
            # Mostly the homelab's backups. As on lugh: lz4 as writes land on the SSDs, recompressed with zstd as bcachefs
            # moves them down to the hard drives (the same pass, so no extra wake-ups).
            extraFormatArgs = [
              "--compression=lz4"
              "--background_compression=zstd"
              "--replicas=2"
              "--erasure_code"
              "--foreground_target=ssd"
              "--metadata_target=ssd"
              "--promote_target=ssd"
              "--background_target=hdd"
            ];
            mountpoint = "/tank";
            mountOptions = tankOptions;
          };
        };
      };
    };
}
