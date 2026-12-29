# modules/features/knowledge-wiki.nix — Private Markdown storage and search over NFSv4.
{
  agentTools,
  config,
  piRoamPackage,
  ...
}:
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
  readerPython = pkgs: pkgs.python3.withPackages (ps: [ ps.pymupdf ]);
  # Use the same pinned provider and OAuth implementation as Pi Roam. The
  # reader has its own state so the chat service never needs internet access.
  astra =
    pkgs:
    let
      app = pkgs.runCommand "knowledge-astra" { } ''
        mkdir -p "$out"
        ln -s ${piRoamPackage pkgs}/lib/node_modules "$out/node_modules"
        cp ${./knowledge-wiki/astra.mjs} "$out/astra.mjs"
      '';
    in
    pkgs.writeShellScriptBin "knowledge-astra" ''
      cd /var/lib/knowledge-reader || exit 1
      exec ${pkgs.util-linux}/bin/flock -w 30 .auth-lock ${pkgs.nodejs_26}/bin/node ${app}/astra.mjs "$@"
    '';
  knowledgeClient =
    pkgs:
    pkgs.writeShellApplication {
      name = "knowledge";
      runtimeInputs = [
        pkgs.openssh
        pkgs.rsync
        pkgs.coreutils
      ];
      text = ''
        usage="Usage: knowledge ingest FILE [FILE ...] [--mode local|hybrid|deep]  (alias: injest)"
        case "''${1:-}" in
          ingest|injest)
            shift
            case "''${1:-}" in
              -h|--help) echo "$usage"; exit 0 ;;
              "") echo "$usage" >&2; exit 2 ;;
            esac
            mode=""
            files=()
            while (( $# )); do
              case "$1" in
                --mode)
                  if [[ -n "$mode" || ! "''${2:-}" =~ ^(local|hybrid|deep)$ ]]; then
                    echo "$usage" >&2; exit 2
                  fi
                  mode=$2
                  shift 2 ;;
                --) shift; files+=("$@"); break ;;
                *) files+=("$1"); shift ;;
              esac
            done
            if (( ! ''${#files[@]} )); then echo "$usage" >&2; exit 2; fi
            for file in "''${files[@]}"; do
              if [[ -n "$mode" && ! "''${file,,}" =~ \.(epub|pdf)$ ]]; then
                echo "Analysis requires a PDF or EPUB." >&2; exit 2
              fi
              if [[ ! -f "$file" || ! -r "$file" || -L "$file" ]]; then
                printf 'Expected a readable local file: %s\n' "$file" >&2
                exit 2
              fi
            done
            for file in "''${files[@]}"; do
              # A relative name containing a colon can look like an rsync host.
              [[ "$file" = /* ]] || file="./$file"
              if [[ -n "$mode" ]]; then digest=$(sha256sum < "$file"); fi
              changes=$(rsync --ignore-existing --itemize-changes --perms --chmod=F600 --times \
                --rsync-path='mountpoint -q /tank && test -d /tank/knowledge/inbox && rsync' \
                -- "$file" nisaba.netbird.cloud:/tank/knowledge/inbox/)
              if [[ -n "$changes" ]]; then
                printf 'Uploaded to the Nisaba inbox: %s\n' "''${file##*/}"
              else
                printf 'Skipped existing inbox file: %s\n' "''${file##*/}"
              fi
              if [[ -n "$mode" ]]; then
                # The SSH command is constant. Never interpolate book names into a shell.
                printf '%s\0%s\0%s' "$mode" "''${digest%% *}" "''${file##*/}" |
                  ssh -T -o BatchMode=yes lugh.netbird.cloud 'knowledge submit'
              fi
            done ;;
          chatgpt-login)
            exec ssh -t -o ExitOnForwardFailure=yes -L 127.0.0.1:1455:127.0.0.1:1455 \
              lugh.netbird.cloud 'sudo -u wiki-reader /run/current-system/sw/bin/knowledge-chatgpt-login' ;;
          books)
            if [[ $# == 1 ]]; then
              exec ssh -T -o BatchMode=yes lugh.netbird.cloud 'knowledge books'
            elif [[ $# == 2 && "$2" =~ ^[a-f0-9]{64}-(local|hybrid|deep)$ ]]; then
              exec ssh -T -o BatchMode=yes lugh.netbird.cloud "knowledge books $2"
            else
              echo 'Usage: knowledge books [ID]' >&2; exit 2
            fi ;;
          help|-h|--help)
            if [[ "''${2:-}" != ingest && "''${2:-}" != injest ]]; then
              ${pkgs.lib.getExe (agentTools pkgs).knowledge} "$@"
            fi
            echo "$usage"
            echo '       knowledge books [ID]'
            echo '       knowledge chatgpt-login' ;;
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
      checks.knowledge-reader = pkgs.runCommand "knowledge-reader-tests" { } ''
        cp -r ${./knowledge-wiki} reader
        cd reader
        ${readerPython pkgs}/bin/python3 -B test_reader.py
        cd ..
        ln -s ${piRoamPackage pkgs}/lib/node_modules node_modules
        echo '{"prompt":"sample","images":[]}' | ${pkgs.nodejs_26}/bin/node \
          --import ./reader/test_astra.mjs reader/astra.mjs > result
        grep -qx reviewed result
        touch "$out"
      '';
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
      systemd.services.nfs-mountd = needsExports // {
        # On a new server mountd forks, then exits if /var/lib/nfs/etab is
        # missing. The upstream nfs-server unit runs exportfs only after mountd.
        serviceConfig.ExecStartPre = [ "${pkgs.nfs-utils}/bin/exportfs -r" ];
      };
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
      reader = "wiki-reader";
      python = "${readerPython pkgs}/bin/python3";
      runReader = "${python} -I ${./knowledge-wiki/reader.py}";
    in
    {
      # The kernel mounts as root. Limit traversal locally because the NAS
      # maps requests from this trusted client to a single file owner.
      users.groups.knowledge-access.members = [
        "pi-roam"
        indexer
        reader
      ];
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
      users.groups.wiki-reader = { };
      users.users.wiki-reader = {
        isSystemUser = true;
        group = reader;
      };
      users.groups.knowledge-reports.members = [
        "pi-roam"
        "twins"
      ];
      systemd.tmpfiles.rules = [
        "d ${exportRoot} 0710 root knowledge-access -"
        "d /var/lib/knowledge-requests 2750 twins wiki-reader -"
        "d /var/lib/knowledge-reports 2750 wiki-reader knowledge-reports -"
        "d /var/lib/knowledge-reader 0700 wiki-reader wiki-reader -"
      ];
      # Restoring a queue must never authorize new cloud work. Checkpoints
      # and drafts can be restored without the OAuth grant or request files.
      backup.exclude = [
        "/var/lib/knowledge-reader/credential.*"
        "/var/lib/knowledge-requests"
      ];
      systemd.services.knowledge-reader = {
        description = "Analyze owner-submitted books for Hermes";
        unitConfig.RequiresMountsFor = "${exportRoot}/inbox";
        environment.KNOWLEDGE_MODELS = models;
        path = [ (astra pkgs) ];
        serviceConfig = {
          Type = "oneshot";
          User = reader;
          WorkingDirectory = "/var/lib/knowledge-reader";
          ExecStart = "${runReader} work";
          ReadWritePaths = [
            "/var/lib/knowledge-reader"
            "/var/lib/knowledge-reports"
          ];
          UMask = "0077";
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
          TimeoutStartSec = "infinity";
          MemoryMax = "4G";
          LimitCORE = 0;
        };
      };
      systemd.timers.knowledge-reader = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnCalendar = "*:*";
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
        (pkgs.writeShellScriptBin "knowledge-chatgpt-login" ''
          exec ${astra pkgs}/bin/knowledge-astra login
        '')
        (pkgs.writeShellScriptBin "knowledge" ''
          case "''${1:-}" in
            submit|books) exec ${runReader} "$@" ;;
          esac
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
