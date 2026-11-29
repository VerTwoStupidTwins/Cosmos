<p align="center"><img src="../../../assets/hosts/nisaba/nisaba.png" alt="Nisaba" width="320"></p>

# nisaba

The NAS, named for the Mesopotamian goddess of grain stores and record-keeping.

> **Planned:** not in the flake yet.

**Hardware:** an AM4 system with 3× 14 TB HDDs and 2× 500 GB SATA SSDs

## What it will run

- **Storage:** one bcachefs array across the HDDs with erasure coding, with the SSDs holding metadata and caching hot
  data, so the disks can spin down when idle
- **Backups:** the target for every host's nightly restic backup, with an off-site copy kept in both directions
- **Media:** Jellyfin, and the ROM library for game streaming from lugh
