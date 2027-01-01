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
  mountShare = name: mode: {
    device = "${peers.nisaba.ip}:${exportRoot}/${name}";
    fsType = "nfs";
    options = [
      mode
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
  };
  readerPython =
    pkgs:
    pkgs.python3.withPackages (ps: [
      ps.pymupdf
      ps.pyyaml
    ]);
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
        usage="Usage: knowledge ingest PATH [PATH ...] [--recursive] [--plan] [--mode local|hybrid|deep]  (alias: injest)"
        case "''${1:-}" in
          pickup)
            exec ${readerPython pkgs}/bin/python3 -EsB ${./knowledge-wiki}/intake.py desktop ;;
          proposals)
            if [[ $# -gt 2 || ( $# == 2 && ! "''${2}" =~ ^[a-z0-9][a-z0-9-]*$ ) ]]; then
              echo 'Usage: knowledge proposals [wiki]' >&2; exit 2
            fi
            exec ssh -T -o BatchMode=yes lugh.netbird.cloud "knowledge proposals ''${2:-}" ;;
          intake-status)
            exec ssh -T -o BatchMode=yes lugh.netbird.cloud 'knowledge intake-status' ;;
          ingest|injest)
            shift
            exec ${readerPython pkgs}/bin/python3 -EsB ${./knowledge-wiki}/ingest.py "$@" ;;
          review-deep)
            if [[ $# != 3 || ! "$2" =~ ^[a-z0-9][a-z0-9-]*$ || "$3" != --astra ]]; then
              echo 'Usage: knowledge review-deep WIKI --astra' >&2; exit 2
            fi
            exec ssh -t lugh.netbird.cloud "sudo -u wiki-reader /run/current-system/sw/bin/knowledge review-deep $2 --astra" ;;
          integrate)
            shift
            if [[ "''${1:-}" != --batch && ! "''${1:-}" =~ ^[a-f0-9]{64}-(local|hybrid|deep)$ ]]; then
              echo 'Usage: knowledge integrate ID [--apply] [--approve-wiki NAME]' >&2; exit 2
            fi
            # SSH parses the command using a remote shell. Restrict every word.
            for arg in "$@"; do
              [[ "$arg" =~ ^[a-z0-9-]+$ ]] || exit 2
            done
            exec ssh -t lugh.netbird.cloud "sudo -u pi-roam /run/current-system/sw/bin/knowledge integrate $*" ;;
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
            echo '       knowledge proposals [wiki] | intake-status | pickup'
            echo '       knowledge integrate ID [--apply] [--approve-wiki NAME]'
            echo "       knowledge integrate --batch WIKI [--skip SLUG] [--reviewed HASH --apply]"
            echo "       knowledge review-deep WIKI --astra"
            echo '       knowledge chatgpt-login' ;;
          search|read|related|sources|status|stats|list|pages|serve)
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
      checks.knowledge-reader =
        pkgs.runCommand "knowledge-reader-tests" { nativeBuildInputs = [ (agentTools pkgs).knowledge ]; }
          ''
            cp -r ${./knowledge-wiki} reader
            cd reader
            ${readerPython pkgs}/bin/python3 -B -m unittest discover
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
      exportOptions = share: mode: [
        mode
        "fsid=${toString share.id}"
        "mountpoint"
        "sync"
        "subtree_check"
        "all_squash"
        "anonuid=1000"
        "anongid=100"
      ];
      # Brigid stages books directly. Keep the reader's input immutable on Lugh.
      exports = lib.mapAttrs' (
        name: share:
        lib.nameValuePair "${exportRoot}/${name}" (
          {
            ${peers.lugh.ip} = exportOptions share share.mode;
          }
          // lib.optionalAttrs (name == "inbox") {
            ${peers.brigid.ip} = exportOptions share "rw";
          }
        )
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
  flake.modules.nixos.knowledge-inbox = {
    boot.supportedFilesystems = [ "nfs" ];
    fileSystems."${exportRoot}/inbox" = mountShare "inbox" "rw";
    # All NFS requests use the NAS owner's identity. Restrict local traversal
    # above the automount so other accounts cannot write through it.
    users.groups.knowledge-access.members = [ "twins" ];
    systemd.tmpfiles.rules = [ "d ${exportRoot} 0710 root knowledge-access -" ];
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
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      program = lib.getExe (agentTools pkgs).knowledge;
      indexer = "wiki-index";
      reader = "wiki-reader";
      python = "${readerPython pkgs}/bin/python3";
      intake = "${python} -EsB ${./knowledge-wiki}/intake.py";
      runReader = "${python} -EsB ${./knowledge-wiki}/reader.py";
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
        name: share: lib.nameValuePair "${exportRoot}/${name}" (mountShare name share.mode)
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
        "d /var/lib/knowledge-pickup 2750 twins knowledge-reports -"
        "d /var/lib/knowledge-requests 2750 twins wiki-reader -"
        "d /var/lib/knowledge-reports 2750 wiki-reader knowledge-reports -"
        "d /var/lib/knowledge-reader 0700 wiki-reader wiki-reader -"
      ];
      # Restoring a queue must never authorize new cloud work. Checkpoints
      # and drafts can be restored without the OAuth grant or request files.
      backup.exclude = [
        "/var/lib/knowledge-reader/credential.*"
        "/var/lib/knowledge-requests"
        "/var/lib/knowledge-pickup"
      ];
      # Only the queue owner may submit analysis. Accept a transcript reference
      # from Pi and verify the human's words via the existing history socket.
      systemd.sockets.hermes-ingest =
        lib.mkIf (config.systemd.services.pi-roam.environment.HERMES_TOOL_MODE == "audit")
          {
            wantedBy = [ "sockets.target" ];
            listenStreams = [ "/run/hermes-ingest.sock" ];
            socketConfig = {
              Accept = true;
              SocketGroup = "pi-roam";
              SocketMode = "0660";
              MaxConnections = 2;
              RemoveOnStop = true;
            };
          };
      systemd.services."hermes-ingest@" = {
        serviceConfig = {
          ExecStart = "${intake} serve";
          User = "twins";
          SupplementaryGroups = [ "knowledge-access" ];
          StandardInput = "socket";
          StandardOutput = "null";
          StandardError = "null";
          ReadWritePaths = [
            "/var/lib/knowledge-requests"
            "/var/lib/knowledge-pickup"
          ];
          UMask = "0077";
          RuntimeMaxSec = 900;
          MemoryMax = "2G";
          NoNewPrivileges = true;
          PrivateNetwork = true;
          RestrictAddressFamilies = [ "AF_UNIX" ];
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          CapabilityBoundingSet = "";
        };
      };
      systemd.services.knowledge-reader = {
        description = "Analyze owner-submitted books for Hermes";
        # Finish the current scan with its original code. The next timer tick
        # after it exits will pick up the new reader without repeating cloud work.
        restartIfChanged = false;
        unitConfig.RequiresMountsFor = [
          "${exportRoot}/inbox"
          wikiRoot
        ];
        environment.KNOWLEDGE_ROOT = wikiRoot;
        environment.KNOWLEDGE_MODELS = models;
        path = [ (astra pkgs) ];
        serviceConfig = {
          # Activation should wait for exec, not hours of book analysis.
          Type = "exec";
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
            review-deep)
              export PATH=${astra pkgs}/bin:$PATH
              exec ${runReader} "$@" ;;
            pickup|receipt) exec ${intake} "$1" ;;
            intake-status) exec ${intake} status ;;
            submit|submit-once|books|integrate|proposals|publication)
              export KNOWLEDGE_PSQL=${pkgs.postgresql}/bin/psql
              export KNOWLEDGE_LINT=${program}
              exec ${runReader} "$@" ;;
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
