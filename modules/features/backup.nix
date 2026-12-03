# modules/features/backup.nix
let
  # hestia, the NAS shared with the brother (he administers it): an SFTP-only account, cosmos-backup, locked into
  # /cosmos-backups on a 200 GB btrfs quota, over NetBird only (policy CosmosBackup). It takes its own read-only
  # snapshot of the folder every night and keeps about 30, out of SFTP's reach: if a host is compromised and deletes
  # its backups, those copies survive. Nothing to run there; pruning is done from here.
  nas = "100.94.252.21";
  user = "cosmos-backup";
in
{
  # Nightly restic backups of each host to hestia, one repository per host (/cosmos-backups/<host>), encrypted here
  # with the host's own password (sops: restic-password) and sent with its own SSH key (sops: backup-ssh-key). Restic
  # dedups, so after the first run a night only sends what changed. The passwords live only in sops: to restore a host
  # that's gone, clone the repo and decrypt its secrets file with the admin age key from 1Password (sops-admin-age).
  #
  # Each host lists what it keeps (backup.paths, backup.exclude, in its system.nix); PostgreSQL, where it runs, is
  # dumped first and the dump backed up instead of its live files. Kept: 7 daily, 4 weekly, 6 monthly, then pruned;
  # `restic check` after each run. Each run writes its result for node_exporter, and lugh alerts (BackupStale) when a
  # host's last good backup is older than it should be: a day and a bit for servers, three days for the desktops.
  #
  # By hand, as root: `restic-backups-hestia snapshots`, `… restore latest --target /tmp/restore --include /home/…`.
  flake.modules.nixos.backup =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.backup;
      host = config.networking.hostName;
      metrics = "/var/lib/restic-metrics";
      dumps = config.services.postgresqlBackup.location;

      rules = pkgs.writeText "backup-rules.yml" (
        builtins.toJSON {
          groups = [
            {
              name = "backups";
              rules = [
                # Over a week, so a laptop that's been away a few days still alerts when it's overdue.
                {
                  alert = "BackupStale";
                  expr = "time() - last_over_time(restic_backup_last_success_timestamp_seconds[7d]) > last_over_time(restic_backup_max_age_seconds[7d])";
                  for = "30m";
                  labels.severity = "warning";
                  annotations.summary = "{{ $labels.host }} hasn't backed up to hestia in {{ $value | humanizeDuration }}";
                }
              ];
            }
          ];
        }
      );
    in
    {
      options.backup = {
        paths = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          description = "What to back up. A path that doesn't exist (yet) is skipped with a warning in the journal.";
        };
        exclude = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "restic exclude patterns.";
        };
        schedule = lib.mkOption {
          type = lib.types.str;
          # After the database dump (01:15) and the Minecraft archive (05:00).
          default = "*-*-* 05:30:00";
          description = "When to back up (systemd OnCalendar); a missed run happens at the next boot or wake.";
        };
        maxAge = lib.mkOption {
          type = lib.types.int;
          default = 26 * 3600;
          description = "Seconds after the last good backup before lugh alerts.";
        };
      };

      config = {
        sops.secrets = {
          backup-ssh-key.sopsFile = ../../secrets/${host}.yaml;
          restic-password.sopsFile = ../../secrets/${host}.yaml;
        };

        services.postgresqlBackup = lib.mkIf config.services.postgresql.enable {
          enable = true;
          backupAll = true;
          # Uncompressed, so restic can dedup one night's dump against the last (and compresses it itself).
          compression = "none";
        };

        backup = {
          paths = lib.optional config.services.postgresql.enable dumps;
          exclude = [
            "/home/*/.cache"
            # gvfs's FUSE mount: root can't even lstat it, and restic then exits 3 ("incomplete"), which counts as
            # a failed run.
            "/home/*/.gvfs"
          ]
          ++ lib.optional config.services.postgresql.enable config.services.postgresql.dataDir;
        };

        services.restic.backups.hestia = {
          repository = "sftp:${user}@${nas}:/cosmos-backups/${host}";
          passwordFile = config.sops.secrets.restic-password.path;
          extraOptions = [
            "sftp.command='ssh ${user}@${nas} -i ${config.sops.secrets.backup-ssh-key.path} -o IdentitiesOnly=yes -o BatchMode=yes -o ServerAliveInterval=60 -s sftp'"
          ];
          initialize = true;
          dynamicFilesFrom = ''
            for p in ${lib.escapeShellArgs cfg.paths}; do
              if [ -e "$p" ]; then echo "$p"; else echo "Not backing up $p: it doesn't exist" >&2; fi
            done
          '';
          inherit (cfg) exclude;
          # Skips any directory with a CACHEDIR.TAG (build tools and browsers mark theirs).
          extraBackupArgs = [ "--exclude-caches" ];
          pruneOpts = [
            "--keep-daily 7"
            "--keep-weekly 4"
            "--keep-monthly 6"
          ];
          runCheck = true;
          inhibitsSleep = true;
          timerConfig = {
            OnCalendar = cfg.schedule;
            Persistent = true;
            RandomizedDelaySec = "10m";
          };
          # Runs however the backup went; systemd says how in SERVICE_RESULT.
          backupCleanupCommand = ''
            now=$(${pkgs.coreutils}/bin/date +%s)
            last=$(${pkgs.gnused}/bin/sed -n 's/^restic_backup_last_success_timestamp_seconds //p' ${metrics}/restic.prom 2>/dev/null || true)
            if [ "$SERVICE_RESULT" = success ]; then ok=1; last=$now; else ok=0; fi
            printf '%s\n' \
              "restic_backup_success $ok" \
              "restic_backup_last_run_timestamp_seconds $now" \
              "restic_backup_last_success_timestamp_seconds ''${last:-0}" \
              "restic_backup_max_age_seconds ${toString cfg.maxAge}" > ${metrics}/.restic.tmp
            mv ${metrics}/.restic.tmp ${metrics}/restic.prom
          '';
        };

        # A run that fails (hestia briefly unreachable, the laptop just woken) tries again before it counts as failed.
        systemd.services.restic-backups-hestia = {
          serviceConfig = {
            Restart = "on-failure";
            RestartSec = "15min";
          };
          unitConfig = {
            StartLimitIntervalSec = "3h";
            StartLimitBurst = 4;
          };
        };

        systemd.tmpfiles.settings.restic-metrics.${metrics}.d.mode = "0755";
        services.prometheus.exporters.node.extraFlags = [ "--collector.textfile.directory=${metrics}" ];
        services.prometheus.ruleFiles = lib.mkIf config.services.prometheus.enable [ rules ];

        # hestia's SSH host key, for the backups' SFTP (the brother sent it, 2026-11-28).
        programs.ssh.knownHosts.hestia-backup = {
          hostNames = [ nas ];
          publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGi9SsNdPJHFqmsNgY6bjkgGVyvhHmTTYGSpo73d35Nc";
        };
      };
    };
}
