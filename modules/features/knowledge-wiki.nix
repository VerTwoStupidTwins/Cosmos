# modules/features/knowledge-wiki.nix — Private Markdown storage and search over NFSv4.
{ agentTools, config, ... }:
let
  models = "http://nabu.netbird.cloud:8080/v1";
  inherit (config.cosmos.netbird) peers;
  shares = {
    wikis = {
      mode = "rw";
      id = 1;
    };
    references = {
      mode = "ro";
      id = 2;
    };
    inbox = {
      mode = "ro";
      id = 3;
    };
  };
  exportRoot = "/srv/knowledge";
  wikiRoot = "${exportRoot}/wikis";
  knowledgeClient =
    pkgs:
    pkgs.writeShellApplication {
      name = "knowledge";
      runtimeInputs = [
        pkgs.openssh
        pkgs.rsync
      ];
      text = ''
        usage="Usage: knowledge ingest FILE [FILE ...]  (alias: injest)"
        case "''${1:-}" in
          ingest|injest)
            shift
            case "''${1:-}" in
              -h|--help) echo "$usage"; exit 0 ;;
              "") echo "$usage" >&2; exit 2 ;;
            esac
            for file in "$@"; do
              if [[ ! -f "$file" || ! -r "$file" || -L "$file" ]]; then
                printf 'Expected a readable local file: %s\n' "$file" >&2
                exit 2
              fi
            done
            for file in "$@"; do
              # A relative name containing a colon can look like an rsync host.
              [[ "$file" = /* ]] || file="./$file"
              changes=$(rsync --ignore-existing --itemize-changes --perms --chmod=F600 --times \
                --rsync-path='mountpoint -q /tank && test -d /tank/knowledge/inbox && rsync' \
                -- "$file" nisaba.netbird.cloud:/tank/knowledge/inbox/)
              if [[ -n "$changes" ]]; then
                printf 'Uploaded to the Nisaba inbox: %s\n' "''${file##*/}"
              else
                printf 'Skipped existing inbox file: %s\n' "''${file##*/}"
              fi
            done ;;
          help|-h|--help)
            if [[ "''${2:-}" != ingest && "''${2:-}" != injest ]]; then
              ${pkgs.lib.getExe (agentTools pkgs).knowledge} "$@"
            fi
            echo "$usage" ;;
          search|read|related|sources|status|stats|list|serve)
            exec ${pkgs.lib.getExe (agentTools pkgs).knowledge} remote "$@" ;;
          *) exec ${pkgs.lib.getExe (agentTools pkgs).knowledge} "$@" ;;
        esac
      '';
    };
in
{
  perSystem =
    { pkgs, ... }:
    {
      packages.knowledge-client = knowledgeClient pkgs;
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
            export KNOWLEDGE_ROOT="$TMPDIR/wikis"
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
      # Export bind mounts so the NFSv4 pseudo-filesystem can traverse the path
      # without making the private archive or its sync state visible.
      exports = lib.mapAttrs' (
        name: share:
        lib.nameValuePair "${exportRoot}/${name}" {
          ${peers.lugh.ip} = [
            share.mode
            "fsid=${toString share.id}"
            "mountpoint"
            "sync"
            "subtree_check"
            "all_squash"
            "anonuid=1000"
            "anongid=100"
          ];
        }
      ) shares;
      needsExports = {
        unitConfig.RequiresMountsFor = builtins.attrNames exports;
        unitConfig.ConditionPathIsMountPoint = "/tank";
      };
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
          # Fail closed if the NAS owner's numeric IDs ever change.
          ExecStartPre = pkgs.writeShellScript "check-knowledge-owner" ''
            test "$(${pkgs.coreutils}/bin/id -u twins):$(${pkgs.coreutils}/bin/id -g twins)" = 1000:100
          '';
          ExecStart =
            "${pkgs.coreutils}/bin/install -d -m 0700 -o twins -g users /tank/knowledge "
            + lib.concatMapStringsSep " " (name: "/tank/knowledge/${name}") (builtins.attrNames shares);
        };
      };
      fileSystems = lib.mapAttrs' (
        name: _:
        lib.nameValuePair "${exportRoot}/${name}" {
          device = "/tank/knowledge/${name}";
          fsType = "none";
          options = [
            "bind"
            "nofail"
            "x-systemd.requires=knowledge-archive.service"
          ];
        }
      ) shares;
      services.nfs = {
        server = {
          enable = true;
          inherit exports;
        };
        settings.nfsd = {
          vers3 = false;
          vers4 = true;
          udp = false;
        };
      };
      systemd.services.nfs-server = needsExports;
      systemd.services.nfs-mountd = needsExports;
      networking.firewall.interfaces."nb-wt0".allowedTCPPorts = [ 2049 ];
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
      client = knowledgeClient pkgs;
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
      # The kernel mounts as root. Limit traversal locally because the NAS
      # maps requests from this trusted client to a single file owner.
      users.groups.knowledge-access.members = [
        "pi-roam"
        indexer
      ];
      systemd.tmpfiles.rules = [ "d ${exportRoot} 0710 root knowledge-access -" ];
      boot.supportedFilesystems = [ "nfs" ];
      fileSystems = lib.mapAttrs' (
        name: share:
        lib.nameValuePair "${exportRoot}/${name}" {
          device = "${peers.nisaba.ip}:${exportRoot}/${name}";
          fsType = "nfs";
          options = [
            share.mode
            "vers=4.2"
            "proto=tcp"
            "hard"
            "nosuid"
            "nodev"
            "noexec"
            "_netdev"
            "nofail"
            "x-systemd.automount"
            "x-systemd.mount-timeout=30s"
          ];
        }
      ) shares;
      systemd.services.pi-roam = {
        # Keep server startup independent of NAS availability. The parent is
        # root-owned and the NAS enforces read-only access to both book shares.
        serviceConfig.ReadWritePaths = [ exportRoot ];
        environment.KNOWLEDGE_ROOT = wikiRoot;
        path = [
          (agentTools pkgs).knowledge
          pkgs.poppler-utils
          pkgs.unzip
        ];
      };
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
          export KNOWLEDGE_ROOT=${wikiRoot}
          export KNOWLEDGE_MODELS=${models}
          exec ${program} "$@"
        '')
      ];
      systemd.services.knowledge-index = {
        description = "Refresh NAS wiki sections and retry missing embeddings";
        after = [
          "postgresql-setup.service"
          "network-online.target"
        ];
        wants = [ "network-online.target" ];
        requires = [ "postgresql-setup.service" ];
        unitConfig.RequiresMountsFor = wikiRoot;
        environment.KNOWLEDGE_ROOT = wikiRoot;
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
      systemd.timers.knowledge-index = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # Retry even when a failed mount prevented the service from starting.
          OnCalendar = "*:0/5";
        };
      };
    };
}
