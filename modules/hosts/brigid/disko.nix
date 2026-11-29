{ inputs, ... }:
let
  # The filesystem needs both its drives: wait for each member device before mounting, not just the first that appears.
  mountOptions = [
    "noatime"
    "x-systemd.requires=dev-fast-root.device"
    "x-systemd.requires=dev-mapper-cryptslow.device"
  ];
  # By PCI slot, not serial (the by-id names carry it, and the repo is public), nor nvmeN (the order changes).
  fastDisk = "/dev/disk/by-path/pci-0000:04:00.0-nvme-1"; # TWSC 512 GB
  slowDisk = "/dev/disk/by-path/pci-0000:03:00.0-nvme-1"; # Intel 760p 1 TB
  luksSettings = {
    allowDiscards = true;
    bypassWorkqueues = true;
    crypttabExtraOpts = [ "tpm2-device=auto" ];
  };
in
{
  hosts.brigid = {
    imports = [ inputs.disko.nixosModules.disko ];

    # One bcachefs over two drives, tiered. Benchmarked 2026-11-29 on the installer: the TWSC reads 1.6-4x faster than
    # the Intel and slows evenly to ~190 MB/s under sustained writes, while the Intel's writes fall from 550 MB/s to
    # stalls of 37 MB/s once its ~12 GB SLC cache fills. So the TWSC takes every write, the metadata and a cache of
    # what's read, and bcachefs moves data down to the Intel in the background, like an SSD in front of a hard drive.
    # A single copy of everything: losing either drive loses the filesystem, which the nightly backup covers.
    #
    # Each drive is its own LUKS volume, which the TPM unlocks at boot (like lugh). The swap is on the fast drive, in
    # LVM inside its LUKS as on tenjin, and big enough to hibernate 12 GB. Same passphrase for both drives.
    disko.devices = {
      disk.fast = {
        type = "disk";
        device = fastDisk;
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
                name = "cryptfast";
                settings = luksSettings;
                content = {
                  type = "lvm_pv";
                  vg = "fast";
                };
              };
            };
          };
        };
      };

      disk.slow = {
        type = "disk";
        device = slowDisk;
        content = {
          type = "gpt";
          partitions.luks = {
            size = "100%";
            content = {
              type = "luks";
              name = "cryptslow";
              settings = luksSettings;
              content = {
                type = "bcachefs";
                filesystem = "root";
                label = "hdd.intel";
                extraFormatArgs = [
                  "--discard"
                  "--force"
                ];
              };
            };
          };
        };
      };

      lvm_vg.fast = {
        type = "lvm_vg";
        lvs = {
          swap = {
            size = "16G";
            content = {
              type = "swap";
              resumeDevice = true;
            };
          };
          root = {
            size = "100%FREE";
            content = {
              type = "bcachefs";
              filesystem = "root";
              label = "ssd.twsc";
              extraFormatArgs = [
                "--discard"
                "--force"
              ];
            };
          };
        };
      };

      bcachefs_filesystems.root = {
        type = "bcachefs_filesystem";
        extraFormatArgs = [
          # lz4 on write, recompressed with zstd as it moves to the slow drive (as on lugh).
          "--compression=lz4"
          "--background_compression=zstd"
          "--foreground_target=ssd"
          "--metadata_target=ssd"
          "--promote_target=ssd"
          "--background_target=hdd"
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
        };
      };
    };
  };
}
