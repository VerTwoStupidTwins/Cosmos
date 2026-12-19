# modules/hosts/macuil/disko.nix
#
# macuil's one NVMe: LVM inside LUKS, which the TPM unlocks at boot (there's no keyboard at the initrd prompt on a
# handheld). The swap sits inside the same LUKS volume as the root, so one unlock opens both and the hibernation image
# is encrypted. bcachefs can't hold a swapfile, hence the separate logical volume.
{ inputs, ... }:
let
  mountOptions = [ "noatime" ];
in
{
  hosts.macuil = {
    imports = [ inputs.disko.nixosModules.disko ];

    disko.devices = {
      disk.main = {
        type = "disk";
        device = "/dev/nvme0n1";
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
                # The passphrase at format time only, handed over by nixos-anywhere --disk-encryption-keys (never in
                # the store). The TPM is enrolled beside it before the first boot (README.md).
                passwordFile = "/tmp/disk.key";
                settings = {
                  allowDiscards = true;
                  bypassWorkqueues = true;
                  crypttabExtraOpts = [ "tpm2-device=auto" ];
                };
                content = {
                  type = "lvm_pv";
                  vg = "macuil";
                };
              };
            };
          };
        };
      };

      lvm_vg.macuil = {
        type = "lvm_vg";
        lvs = {
          # Hibernation writes RAM out here; 32 GB holds all 24 GB of the Ally X's memory with room to spare.
          swap = {
            size = "32G";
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
              label = "macuil.root";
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
        # Writes go out lz4-compressed, which costs almost nothing, and bcachefs recompresses them with zstd in the
        # background when the disk is idle. Game files are mostly compressed already, so the gain is in the system.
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
        };
      };
    };
  };
}
