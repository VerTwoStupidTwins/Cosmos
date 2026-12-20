# odin

The main laptop, named for the Norse god of wisdom who wanders the world in search of knowledge. tenjin stays on as the
note-taking laptop.

**Hardware:** ASUS Zenbook 14 (UX3402ZA), Intel i5-1240P, 8 GB, 1 TB Samsung 990 EVO Plus

## What it runs

- **Desktop:** niri with the cosmos-shell bar, themed from the wallpaper, as on tenjin and brigid
- **Homelab control:** deploys to the other hosts (heavy builds go to lugh) and shows the homelab plate on the bar

**Disks:** LUKS, opened by a passphrase at boot, holding LVM with a 12 GB swap for hibernation and bcachefs for the
rest. Linux sees no TPM: turning on Intel PTT in the BIOS would let it unlock the disk as on macuil.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)

## Installing

As for [macuil](../macuil/README.md#installing), from the stock NixOS minimal ISO on a Ventoy stick, over Wi-Fi: the host
key made ahead of time and added to sops, the owner's key put in by password, the hardware report taken with serial
numbers blanked, then `nixos-anywhere --phases disko,install --extra-files <dir>`, typing the disk passphrase (kept in
1Password). After the first boot: join NetBird and add odin to `modules/netbird-policies.nix`.
