# modules/features/romm.nix
{
  # RomM, the ROM library: it scans the ROMs, fetches their art and descriptions, and takes uploads and serves
  # downloads from a web page, at roms.gatica.one over NetBird only. Games are played through Wolf's EmulationStation
  # (ES-DE), which reads the same folder: in Wolf's config.toml (its own state, not Nix) that app mounts
  # /games/romm/library/roms at /ROMs, read-only.
  #
  # Sign-in is RomM's own for now: the first visit runs its setup wizard, which makes the admin account.
  flake.modules.nixos.romm =
    { config, lib, ... }:
    let
      cfg = config.services.romm;
      port = 8098;
      library = "${cfg.dataDir}/library";
    in
    {
      services.romm = {
        enable = true;
        inherit port;
        # In the games subvolume, beside Wolf's state: the library is ROMs and disc images, too big for the system's.
        # RomM fixes the library at <dataDir>/library; ROMs go in library/roms/<console>, BIOS files in
        # library/bios/<console>.
        dataDir = "/games/romm";
        nginx.virtualHost = "roms.gatica.one";
      };

      # Two other writers than RomM: the owner, copying ROMs in with rsync, and Wolf's game containers, reading them as
      # uid 1000, which has none of the host's groups. So what RomM writes stays readable by all and writable by its
      # group, which the owner is in, and the library folders keep that group for what is made inside them (setgid).
      systemd.services = lib.genAttrs [ "romm" "romm-worker" "romm-scheduler" "romm-watcher" ] (_: {
        serviceConfig.UMask = "0002";
      });
      systemd.tmpfiles.settings."11-romm-library" =
        lib.genAttrs
          [
            "${library}/roms"
            "${library}/bios"
          ]
          (_: {
            d = {
              mode = "2775";
              inherit (cfg) user group;
            };
          });
      users.users.twins.extraGroups = [ cfg.group ];

      topology.self.services.romm = {
        name = "RomM";
        info = "roms.gatica.one";
        details.role.text = "ROM library for the emulators streamed through Wolf.";
      };

      # The nixpkgs module makes the nginx site itself (frontend, API, downloads through X-Accel-Redirect); this adds
      # the certificate, the NetBird-only access, the start-page card and the probe.
      web.sites.roms = {
        monitoredUnits = [
          "romm"
          "romm-worker"
          "romm-scheduler"
          "romm-watcher"
        ];
        selfServed = true;
        healthPath = "/api/heartbeat";
        homepage = {
          name = "RomM";
          group = "Library";
          icon = "romm.png";
          description = "Games for the emulators";
        };
      };

      # The application module owns nginx, so the web site has no local proxy port.
      monitor.ports.romm = port;
    };
}
