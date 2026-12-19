# macuil

The handheld, named for Macuilxochitl, the Aztec god of games, play and gambling.

**Hardware:** ASUS ROG Ally X (RC72LA), Ryzen Z1 Extreme, 24 GB, 1 TB NVMe

## What it runs

- **Gaming mode:** boots into Steam's Deck UI in gamescope ([Jovian-NixOS](https://github.com/Jovian-Experiments/Jovian-NixOS));
  "Switch to Desktop" opens Plasma
- **Handheld Daemon:** the controller, back buttons, TDP and RGB, with its overlay on the Armoury Crate button
- **Streaming:** Moonlight for games from lugh's Wolf
- **Sleep:** suspend, then hibernate after three hours (s2idle drains the battery)
- **Power:** restart and shut down from Steam's power menu (or Plasma's). Holding the power button cuts the power with no
  shutdown: bcachefs then recovers, but what was written in the last moments is lost (a Steam client update came back
  as 2,240 empty files and a crash-looping UI, 2026-12-19). If Steam's UI ever crash-loops with SIGBUS, move
  `~/.local/share/Steam` aside and it downloads a fresh client.

**Disks:** LUKS, unlocked by the TPM (PCR 7; Secure Boot is off), holding LVM with a 32 GB swap for hibernation and
bcachefs for the rest. The passphrase still opens it from a USB keyboard if the TPM won't, for example after a BIOS
update.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)


## Installing

From a USB stick with the stock NixOS minimal ISO, over Wi-Fi (the Steam Deck dock's Ethernet didn't work for this).
Pick the ISO's **latest kernel** boot entry: only that one has bcachefs. Update the BIOS from Windows first.

1. Turn Secure Boot off in the BIOS (hold Volume Down, press Power).
2. Make the host's SSH key ahead of time, so macuil can read the shared secrets (the owner's password) on its first boot:
   `ssh-keygen -t ed25519 -N '' -C root@macuil -f <dir>/etc/ssh/ssh_host_ed25519_key`, with `<dir>` a private folder
   outside the repo. Add its age key (`ssh-to-age < …pub`) to `.sops.yaml` as `macuil`, in the shared rule and its own
   `secrets/macuil.yaml` rule, then `sops updatekeys secrets/common.yaml`. Add the public key to
   `modules/base/known-hosts.nix`.
3. Boot the stick, join Wi-Fi with `nmtui`, `sudo passwd root`, and put the owner's key in `/root/.ssh/authorized_keys`
   by password with only password auth offered (`-o PubkeyAuthentication=no`): the agent's several keys count as failed
   logins, and sshd then refuses the address for a while ("Not allowed at this time").
4. Take the hardware report, blank its serial numbers (the repo is public), and add it to Git so the flake sees it:
   `ssh root@<address> nix --extra-experimental-features 'nix-command flakes' run nixpkgs#nixos-facter > modules/hosts/macuil/facter.json`,
   then `sed -i -E 's/("serial[a-z_]*": *)"[^"]*"/\1""/I'` on it and `git add` it.
5. Install without rebooting; disko asks for the disk passphrase (keep it in 1Password):
   `nix run nixpkgs#nixos-anywhere -- --flake .#macuil --phases disko,install --extra-files <dir> root@<address>`
6. Before rebooting, check the ESP: `fsck.vfat -n /dev/nvme0n1p1` after unmounting, and `efibootmgr` shows "Linux Boot
   Manager". On the first try (2026-12-19) the install never got as far as the system, and the ESP held bcachefs
   journal blocks; reformatting the ESP and running step 5 again with `--disko-mode mount` (no reformat, LUKS already
   open) installed cleanly.
7. Reboot, type the passphrase once, then enrol the TPM from the installed system:
   `ssh -t twins@<address> sudo systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 /dev/disk/by-partlabel/disk-main-luks`.
   Not from the installer: Ventoy starts it through shim, which measures its SBAT data into PCR 7, so a TPM key made
   there doesn't match a normal boot.
8. Delete `<dir>`, commit `facter.json` and the sops changes. Join NetBird (`netbird up` with a setup key), then add
   macuil to `modules/netbird-policies.nix` (its IP, and a group that reaches lugh's Wolf and binary cache).
