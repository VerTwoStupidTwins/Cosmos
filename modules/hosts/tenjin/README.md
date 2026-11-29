<p align="center"><img src="../../../assets/hosts/tenjin/tenjin.png" alt="Tenjin" width="320"></p>

# tenjin

The main workstation, named for the Japanese god of scholarship.

**Hardware:** Lenovo ThinkPad C13 Yoga Chromebook ("Morphius"), on MrChromebox's UEFI firmware

## What it runs

- **Desktop:** niri with the Quickshell bar, themed from the wallpaper
- **Convertible:** screen rotation, tablet mode, touch edge swipes, pen support, and Krita for drawing
- **Homelab control:** deploys to the other hosts, pushes to the binary cache, and shows the homelab plate on the bar
- **Snapshots** of home, plus a restic backup to the NAS every day at 13:00 (a missed day runs at the next boot or wake)

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)
