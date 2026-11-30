<p align="center"><img src="../../../assets/hosts/kuebiko/kuebiko.png" alt="Kuebiko" width="320"></p>

# kuebiko

The camera recorder, named for the Japanese scarecrow god who never moves from his field but sees everything that
passes.

**Hardware:** Dell OptiPlex 3060 tower, Intel Core i5-8500, 16 GB, NVIDIA RTX A2000; 128 GB SSD for the system, 4 TB
IronWolf for the recordings

## What it runs

- **Frigate** (to come): records the cameras and detects people, cars and animals as they pass, on the A2000

**Disks:** two separate bcachefs filesystems, no encryption: the system on the SSD, recordings alone on the IronWolf
(mounted at `/var/lib/frigate`), so a full or failed recordings drive never takes the system down.

Config: [`system.nix`](system.nix) · disks: [`disko.nix`](disko.nix)
