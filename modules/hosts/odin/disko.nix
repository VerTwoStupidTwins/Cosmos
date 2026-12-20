# modules/hosts/odin/disko.nix
#
# odin's one NVMe: LVM inside LUKS, opened by a passphrase at boot. Linux sees no TPM (Intel PTT is likely off in the
# BIOS), so there's nothing to unlock it with yet; once PTT is on, enrol the TPM as on macuil (README.md). The swap sits
# inside the same LUKS volume as the root, so one unlock opens both and the hibernation image is encrypted. bcachefs
# can't hold a swapfile, hence the separate logical volume.
{ inputs, ... }:
let
  mountOptions = [ "noatime" ];
in
{
  hosts.odin = {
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
                # No passwordFile: disko asks for the passphrase while it formats, so it never sits in a file.
                settings = {
                  allowDiscards = true;
                  bypassWorkqueues = true;
                };
                content = {
                  type = "lvm_pv";
                  vg = "odin";
                };
              };
            };
          };
        };
      };

      lvm_vg.odin = {
        type = "lvm_vg";
        lvs = {
          # Hibernation writes RAM out here; 12 GB holds all 8 GB of memory with room to spare.
          swap = {
            size = "12G";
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
              label = "odin.root";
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
        # background when the disk is idle.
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
