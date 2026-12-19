# macuil

The handheld, named for Macuilxochitl, the Aztec god of games, play and gambling.

**Hardware:** ASUS ROG Ally X (RC72LA), Ryzen Z1 Extreme, 24 GB, 1 TB NVMe

## What it runs

- **Gaming mode:** boots into Steam's Deck UI in gamescope ([Jovian-NixOS](https://github.com/Jovian-Experiments/Jovian-NixOS));
  "Switch to Desktop" opens Plasma
- **Handheld Daemon:** the controller, back buttons, TDP and RGB, with its overlay on the Armoury Crate button
- **Streaming:** Moonlight for games from lugh's Wolf
- **Sleep:** suspend, then hibernate after three hours (s2idle drains the battery)

**Disks:** LUKS, unlocked by the TPM (PCR 7; Secure Boot is off), holding LVM with a 32 GB swap for hibernation and
bcachefs for the rest. The passphrase still opens it from a USB keyboard if the TPM won't, for example after a BIOS
update.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)

## Installing

Over the network from lugh (`modules/features/netboot.nix`). The Ally X has no Ethernet port: use a USB-C Ethernet
adapter or dock that its UEFI can network-boot from (RTL8153-based ones usually can). Update the BIOS from Windows first.

1. Turn Secure Boot off in the BIOS (hold Volume Down, press Power).
2. Make the host's SSH key ahead of time, so macuil can read the shared secrets (the owner's password) on its first boot:
   `ssh-keygen -t ed25519 -N '' -C macuil -f <dir>/etc/ssh/ssh_host_ed25519_key`, with `<dir>` a private folder outside
   the repo. Add its age key (`ssh-to-age < …pub`) to `.sops.yaml` as `macuil`, in the shared rule and its own
   `secrets/macuil.yaml` rule, then `sops updatekeys secrets/common.yaml`. Add the public key to
   `modules/base/known-hosts.nix`.
3. Put the LUKS passphrase in a file, for example `/tmp/disk.key` on tenjin (no trailing newline).
4. `netboot start`, then boot the Ally from the network (Boot Menu in the BIOS). It comes up as `installer`.
5. Take the hardware report and add it to Git so the flake sees it:
   `ssh root@<address> nixos-facter > modules/hosts/macuil/facter.json && git add modules/hosts/macuil/facter.json`
6. Install without rebooting:
   `nix run nixpkgs#nixos-anywhere -- --flake .#macuil --phases disko,install --disk-encryption-keys /tmp/disk.key /tmp/disk.key --extra-files <dir> root@<address>`
7. Enrol the TPM from the installer, so the first boot needs no keyboard. With Secure Boot off, PCR 7 is the same in
   the installer as in the installed system:
   `ssh root@<address> systemd-cryptenroll --unlock-key-file=/tmp/disk.key --tpm2-device=auto --tpm2-pcrs=7 /dev/disk/by-partlabel/disk-main-luks`
8. `ssh root@<address> reboot`, then `netboot stop` and delete the key file and `<dir>`.
9. Commit `facter.json` and the sops changes. Join NetBird (`netbird up` with a setup key), then add macuil to
   `modules/netbird-policies.nix` (its IP, and a group that reaches lugh's Wolf and binary cache).
