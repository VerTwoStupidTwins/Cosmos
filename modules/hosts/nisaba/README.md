<p align="center"><img src="../../../assets/hosts/nisaba/nisaba.png" alt="Nisaba" width="320"></p>

# nisaba

The NAS, named for the Mesopotamian goddess of grain stores and record-keeping.

**Hardware:** ASRock B550M Pro4, AMD Ryzen 3 PRO 4350G, 64 GB; 2 TB NVMe for the system, 3× 14 TB Seagate Exos and
2× 512 GB SATA SSDs for the array

## What it runs

- **Storage:** one bcachefs array (`/tank`) across the HDDs with erasure coding, with the SSDs holding metadata,
  taking writes and caching hot data, so the disks can spin down when idle
- **Backups:** the target for every host's nightly restic backup, with an off-site copy kept in both directions
- **Media:** Jellyfin, and the ROM library for game streaming from lugh
- **Subtitles:** Bazarr on loopback uses Whisper large-v3 on the Arc Pro B50 for language detection and transcription.
  Only dialogue and the series name go to Nabu for translation ([`subtitles.nix`](subtitles.nix)).

**Disks:** every drive is its own LUKS volume. The TPM unlocks them at boot; if it won't, the initrd answers SSH on
port 2222 from the LAN for the passphrase (`ssh -p 2222 root@<address>`). The system is a bcachefs on the NVMe alone;
the array mounts with `nofail`, so a degraded array never stops the boot.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)
