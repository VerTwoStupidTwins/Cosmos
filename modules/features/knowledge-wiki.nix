# modules/features/knowledge-wiki.nix — Markdown publication and private knowledge retrieval.
{ agentTools, ... }:
let
  models = "http://nabu.netbird.cloud:8080/v1";
  snapshot = "/var/lib/knowledge/incoming/catalog.json";
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks.knowledge =
        pkgs.runCommand "knowledge-integration"
          {
            nativeBuildInputs = [
              (agentTools pkgs).knowledge
              (pkgs.postgresql.withPackages (p: [ p.pgvector ]))
              pkgs.python3
            ];
          }
          ''
            export PGHOST="$TMPDIR" PGDATABASE=postgres
            export KNOWLEDGE_DATABASE="host=$PGHOST dbname=postgres"
            export KNOWLEDGE_SNAPSHOT="$TMPDIR/snapshot.json"
            initdb -D db --auth-local=peer --auth-host=reject
            pg_ctl -D db -l postgres.log -o "-k $PGHOST -h \"\"" start
            trap 'pg_ctl -D db stop' EXIT
            python3 ${./agent-tools/knowledge/test_postgres.py}
            touch "$out"
          '';
    };
  flake.modules.nixos.knowledge-archive =
    { pkgs, lib, ... }:
    let
      drive = pkgs.writeShellApplication {
        name = "knowledge-drive";
        runtimeInputs = [
          pkgs.rclone
          pkgs.util-linux
        ];
        text = ''
          umask 077
          mountpoint -q /tank
          cd /tank/knowledge
          test -s wikis/index.md
          test -f RCLONE_TEST
          exec 9>.drive-lock
          flock -n 9
          args=()
          case "''${1:-}" in
            preview) args+=(--resync --dry-run) ;;
            pair) args+=(--resync --resync-mode path1) ;;
            "") test -f .drive-enabled ;;
            *) echo "Use preview, pair, or no arguments" >&2; exit 2 ;;
          esac
          exec rclone bisync /tank/knowledge knowledge: \
            --workdir /tank/knowledge/.bisync --check-access --max-delete 5 \
            --conflict-resolve none --conflict-loser num --drive-skip-gdocs \
            --include /RCLONE_TEST --include '/wikis/**.md' "''${args[@]}"
        '';
      };
    in
    {
      # /tank can be absent at boot. Never populate a shadow library on the root disk.
      systemd.services.knowledge-archive = {
        wantedBy = [ "multi-user.target" ];
        unitConfig.RequiresMountsFor = "/tank";
        unitConfig.ConditionPathIsMountPoint = "/tank";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.coreutils}/bin/install -d -m 0700 -o twins -g users /tank/knowledge";
        };
      };
      backup.paths = [ "/tank/knowledge" ];
      # Initial pairing is manual. An ordinary timer run must never choose a winner
      # after a conflict, an absent array or lost synchronization state.
      systemd.services.knowledge-drive = {
        after = [
          "knowledge-archive.service"
          "network-online.target"
        ];
        wants = [ "network-online.target" ];
        requires = [ "knowledge-archive.service" ];
        unitConfig = {
          ConditionPathIsMountPoint = "/tank";
          ConditionPathExists = "/tank/knowledge/.drive-enabled";
        };
        serviceConfig = {
          User = "twins";
          Type = "oneshot";
          UMask = "0077";
          NoNewPrivileges = true;
          PrivateTmp = true;
        };
        serviceConfig.ExecStart = lib.getExe drive;
      };
      systemd.timers.knowledge-drive = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*:0/15";
          Persistent = true;
        };
      };
      environment.systemPackages = [
        (agentTools pkgs).knowledge
        pkgs.rclone
        drive
      ];
    };
  flake.modules.nixos.knowledge-client =
    { pkgs, lib, ... }:
    let
      client = pkgs.writeShellApplication {
        name = "knowledge";
        runtimeInputs = [ pkgs.openssh ];
        text = ''
          case "''${1:-}" in
            search|read|related|sources|status|stats|list|serve)
              exec ${lib.getExe (agentTools pkgs).knowledge} remote "$@" ;;
            *) exec ${lib.getExe (agentTools pkgs).knowledge} "$@" ;;
          esac
        '';
      };
    in
    {
      environment.systemPackages = [ client ];
      home-manager.sharedModules = [
        {
          programs.mcp.servers.knowledge = {
            command = lib.getExe client;
            args = [ "serve" ];
          };
        }
      ];
    };
  flake.modules.nixos.knowledge-server =
    { pkgs, lib, ... }:
    let
      program = lib.getExe (agentTools pkgs).knowledge;
      indexer = "wiki-index";
    in
    {
      users.groups.wiki-index = { };
      users.users.wiki-index = {
        isSystemUser = true;
        group = indexer;
      };
      services.postgresql.ensureUsers = [
        { name = indexer; }
        { name = "pi-roam"; }
      ];
      # Broad grants on the memory schemas must not follow this read-only integration.
      systemd.services.postgresql-setup.script = lib.mkAfter ''
        psql -X -v ON_ERROR_STOP=1 -d homelab <<'SQL'
        CREATE SCHEMA IF NOT EXISTS wiki AUTHORIZATION "wiki-index";
        GRANT USAGE ON SCHEMA wiki TO twins, "pi-roam";
        ALTER DEFAULT PRIVILEGES FOR ROLE "wiki-index" IN SCHEMA wiki
          GRANT SELECT ON TABLES TO twins, "pi-roam";
        GRANT SELECT ON ALL TABLES IN SCHEMA wiki TO twins, "pi-roam";
        SQL
      '';
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "knowledge" ''
          export KNOWLEDGE_MODELS=${models}
          exec ${program} "$@"
        '')
      ];
      systemd.tmpfiles.rules = [ "d /var/lib/knowledge/incoming 2750 twins wiki-index -" ];
      systemd.services.knowledge-index = {
        description = "Refresh published wiki sections and retry missing embeddings";
        after = [
          "postgresql-setup.service"
          "network-online.target"
        ];
        wants = [ "network-online.target" ];
        requires = [ "postgresql-setup.service" ];
        unitConfig.ConditionPathExists = snapshot;
        environment.KNOWLEDGE_MODELS = models;
        serviceConfig = {
          Type = "oneshot";
          User = indexer;
          ExecStart = "${program} index";
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
          TimeoutStartSec = "30min";
        };
      };
      systemd.paths.knowledge-index = {
        wantedBy = [ "multi-user.target" ];
        pathConfig.PathChanged = snapshot;
      };
      systemd.timers.knowledge-index = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitInactiveSec = "15min";
        };
      };
    };
}
