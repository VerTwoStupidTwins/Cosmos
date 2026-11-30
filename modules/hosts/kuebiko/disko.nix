{ inputs, lib, ... }:
let
  # By SATA port, not serial (the by-id names carry it, and the repo is public), nor sdX (the order can change).
  ssd = "/dev/disk/by-path/pci-0000:00:17.0-ata-4"; # Gigastone 128 GB
  hdd = "/dev/disk/by-path/pci-0000:00:17.0-ata-1"; # Seagate IronWolf 4 TB
in
{
  hosts.kuebiko = {
    imports = [ inputs.disko.nixosModules.disko ];

    # Two separate bcachefs filesystems, no LUKS: the system on the SSD, and the IronWolf for Frigate's recordings
    # and clips alone, so a full or failing recordings drive never takes the system with it. A single copy of each;
    # the recordings aren't backed up (they age out on their own), the system's state is.
    disko.devices = {
      disk.ssd = {
        type = "disk";
        device = ssd;
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              size = "2G";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };

            root = {
              size = "100%";
              content = {
                type = "bcachefs";
                filesystem = "system";
                label = "ssd.gigastone";
                extraFormatArgs = [
                  "--discard"
                  "--force"
                ];
              };
            };
          };
        };
      };

      disk.hdd = {
        type = "disk";
        device = hdd;
        content = {
          type = "gpt";
          partitions.recordings = {
            size = "100%";
            content = {
              type = "bcachefs";
              filesystem = "recordings";
              label = "hdd.ironwolf";
              extraFormatArgs = [ "--force" ];
            };
          };
        };
      };

      bcachefs_filesystems = {
        system = {
          type = "bcachefs_filesystem";
          extraFormatArgs = [ "--compression=lz4" ];
          subvolumes = {
            "subvolumes/root" = {
              mountpoint = "/";
              mountOptions = [ "noatime" ];
            };
            "subvolumes/home" = {
              mountpoint = "/home";
              mountOptions = [ "noatime" ];
            };
            "subvolumes/nix" = {
              mountpoint = "/nix";
              mountOptions = [ "noatime" ];
            };
          };
        };

        # Frigate's media only (frigate.nix): its config, database and model cache stay on the SSD. Video is
        # compressed already. nofail: kuebiko still boots without the drive, and Frigate waits for it.
        recordings = {
          type = "bcachefs_filesystem";
          subvolumes = lib.genAttrs' [ "recordings" "clips" "exports" ] (name: {
            name = "subvolumes/${name}";
            value = {
              mountpoint = "/var/lib/frigate/${name}";
              mountOptions = [
                "noatime"
                "nofail"
                "x-systemd.device-timeout=30s"
              ];
            };
          });
        };
      };
    };
  };
}
