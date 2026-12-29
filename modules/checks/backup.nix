# modules/checks/backup.nix
# Inspect only path metadata. Serializing entire units would pull unrelated build dependencies into CI.
{ config, lib, ... }:
let
  describe =
    host: system:
    let
      c = system.config;
      job = c.services.restic.backups.nisaba or null;
      pg = c.services.postgresqlBackup;
      registry = config.cosmos.serviceRegistry.${host};
    in
    {
      paths = c.backup.paths or [ ];
      exclude = if job == null then [ ] else job.exclude;
      scheduled = registry.backupScheduled;
      services = registry.state;
      volumes = lib.mapAttrs (
        _: container: lib.filter (v: !(lib.hasSuffix ":ro" v)) container.volumes
      ) c.virtualisation.oci-containers.containers;
      database = if c.services.postgresql.enable then c.services.postgresql.dataDir else null;
      required =
        lib.optionalAttrs c.services.postgresql.enable {
          postgresql = if pg.enable && pg.backupAll then pg.location else null;
        }
        // lib.optionalAttrs (c.services.minecraft-servers.enable or false) {
          minecraft =
            if c.systemd.timers.minecraft-nightly.enable or false then
              "/games/minecraft-backups/latest.tar.zst"
            else
              null;
        }
        // lib.optionalAttrs c.services.forgejo.enable { forgejo = c.services.forgejo.stateDir; }
        // lib.optionalAttrs (c.systemd.services ? knowledge-archive) { knowledge = "/tank/knowledge"; }
        // lib.optionalAttrs (c.systemd.services ? pi-roam) { pi = "/var/lib/pi-roam"; }
        // lib.optionalAttrs (c.users.users ? notes) { notes = c.users.users.notes.home; }
        // lib.optionalAttrs (c.services.romm.enable or false) {
          romm = c.services.romm.dataDir;
        };
    };
  metadata = lib.mapAttrs describe config.flake.nixosConfigurations;
in
{
  perSystem =
    { pkgs, ... }:
    let
      input = pkgs.writeText "backup-paths.json" (builtins.toJSON metadata);
      report = pkgs.runCommand "backup-coverage.md" { } ''
        ${lib.getExe pkgs.python3} ${./backup/coverage.py} ${input} > "$out"
      '';
    in
    {
      packages.backup-coverage = report;
      checks.backup-coverage = pkgs.runCommand "backup-coverage-check" { } ''
        ${lib.getExe pkgs.python3} -B ${./backup}/test_coverage.py
        ${lib.getExe pkgs.python3} ${./backup/coverage.py} ${input} --check ${./backup/review.json}
        touch "$out"
      '';
    };
}
