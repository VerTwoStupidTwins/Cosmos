# modules/features/memory-store.nix
{
  # The homelab's knowledge database ("homelab" on lugh's PostgreSQL) and what fills it.
  #
  # The memory service: the Rust memory server (agent-tools/memory) serving MCP over HTTP on loopback for Hermes and
  # its memory plugin (hermes.nix), and consolidating conversations once they go quiet. Its truth — items, topics,
  # exchanges and every change to them — lives in PostgreSQL beside the index derived from it, so anything derived can
  # be wiped and rebuilt at any time. On its first start it took over the old Matrix agent's database file, and moved
  # that file's points into PostgreSQL once; Qdrant, which used to hold the vectors, is gone with the move.
  #
  # Search by meaning in the notes vaults: each vault's sections are indexed in the same database under a source type
  # of their own, embedded and reranked by nabu's models, and a <collection>-index service keeps them in step. The
  # notes tools search them (memory.vaultSearchArgs). A new source — books next — is an adapter that writes rows here:
  # no new service, no new tooling.
  flake.modules.nixos.memory-store =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      database = "homelab";
      dsn = "host=/run/postgresql dbname=${database}";

      servicePort = 8095;
      stateDir = "/var/lib/memory";
      agentDatabase = "/var/lib/agent/memory.sqlite";

      memory = pkgs.rustPlatform.buildRustPackage {
        pname = "memory";
        version = "0.1.0";
        src = ./agent-tools/memory;
        cargoLock.lockFile = ./agent-tools/memory/Cargo.lock;
        # Under Nix, libsqlite3-sys links the system SQLite rather than its bundled copy.
        buildInputs = [ pkgs.sqlite ];
        meta.mainProgram = "memory";
      };

      # Each vault by its collection's name, where the notes vaults are (notes.nix).
      indexedVaults = lib.optionalAttrs (config ? notes) (
        {
          notes = config.notes.vault;
        }
        // lib.mapAttrs' (name: path: lib.nameValuePair "notes-${name}" path) config.notes.extraVaultPaths
      );
      vaultSearchArgs = collection: [
        "--database"
        dsn
        "--collection"
        collection
        "--models"
        "http://nabu.netbird.cloud:8080/v1"
        # Obsidian Copilot's saved chats and skill docs: the plugin's files, not the owner's notes.
        "--exclude"
        "copilot"
      ];

      # Once, before the first start: a consistent copy of the old Matrix agent's memory database, if there is one.
      takeOver = pkgs.writeShellScript "memory-take-over" ''
        if [ ! -e ${stateDir}/memory.sqlite ] && [ -e ${agentDatabase} ]; then
          ${lib.getExe pkgs.sqlite} ${agentDatabase} ".backup '${stateDir}/memory.sqlite'"
          chown memory:memory ${stateDir}/memory.sqlite
          echo "memory: took over the agent's database (${agentDatabase})"
        fi
      '';
    in
    {
      options.memory = {
        url = lib.mkOption {
          type = lib.types.str;
          readOnly = true;
          default = "http://127.0.0.1:${toString servicePort}/mcp";
          description = "The memory service's MCP endpoint, for Hermes.";
        };
        vaultSearchArgs = lib.mkOption {
          type = lib.types.functionTo (lib.types.listOf lib.types.str);
          readOnly = true;
          default = vaultSearchArgs;
          description = "The notes tool's arguments for searching a vault's sections by meaning.";
        };
      };

      config = lib.mkMerge [
        {
          users.users.memory = {
            isSystemUser = true;
            group = "memory";
          };
          users.groups.memory = { };

          systemd.services.memory = {
            description = "Long-term memory (MCP over HTTP on loopback)";
            wantedBy = [ "multi-user.target" ];
            after = [
              "postgresql.service"
              "network-online.target"
            ];
            wants = [
              "postgresql.service"
              "network-online.target"
            ];
            serviceConfig = {
              User = "memory";
              Group = "memory";
              StateDirectory = "memory";
              StateDirectoryMode = "0700";
              ExecStartPre = "+${takeOver}";
              ExecStart = lib.escapeShellArgs [
                (lib.getExe memory)
                "--database"
                dsn
                # The old SQLite file, moved into PostgreSQL on the first start only.
                "--import"
                "${stateDir}/memory.sqlite"
                # grafana and the owner inspect with psql; notes and Hermes write through their tools.
                "--reader"
                "grafana"
                "--reader"
                "twins"
                "--writer"
                "notes"
                "--writer"
                "hermes"
                # nabu's llama-swap: embedding, reranker, and helper for consolidation.
                "--models"
                "http://nabu.netbird.cloud:8080"
                "--listen"
                "127.0.0.1:${toString servicePort}"
                "--hermes"
              ];
              Restart = "always";
              RestartSec = 5;
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              ProtectKernelTunables = true;
              ProtectKernelModules = true;
              ProtectControlGroups = true;
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                "AF_UNIX"
              ];
              RestrictNamespaces = true;
              LockPersonality = true;
              MemoryDenyWriteExecute = true;
              SystemCallArchitectures = "native";
            };
          };

          monitor = {
            units = [ "memory" ];
            ports.memory = servicePort;
          };
        }

        {
          # Re-embeds a vault's notes as they change (a few seconds after a save), and at least hourly; searches catch
          # up on anything newer themselves.
          systemd.services = lib.mapAttrs' (
            collection: vault:
            lib.nameValuePair "${collection}-index" {
              description = "Keep the search index of the vault at ${vault} in step with it";
              wantedBy = [ "multi-user.target" ];
              wants = [ "network-online.target" ];
              after = [
                "network-online.target"
                "netbird-wt0.service"
                "postgresql.service"
              ];
              serviceConfig = {
                ExecStart = lib.escapeShellArgs (
                  [
                    (lib.getExe config.notes.package)
                    "--vault"
                    vault
                    "index"
                  ]
                  ++ vaultSearchArgs collection
                );
                # The notes role: reads the vault, writes its chunks to PostgreSQL over the local socket.
                User = "notes";
                Group = "notes";
                ProtectHome = true;
                PrivateTmp = true;
                NoNewPrivileges = true;
                Restart = "always";
                RestartSec = 30;
              };
            }
          ) indexedVaults;

          monitor.units = map (collection: "${collection}-index") (lib.attrNames indexedVaults);
        }
        {
          # The knowledge database joins the instance hermes-hosts declares (incidents, hosts): one more database and
          # two more roles, and pgvector for the vectors. Its data dumps with every other database nightly.
          services.postgresql = {
            enable = true;
            package = pkgs.postgresql.withPackages (ps: [ ps.pgvector ]);
            ensureDatabases = [ database ];
            ensureUsers = map (name: { inherit name; }) [
              "memory"
              "notes"
            ];
          };

          # The knowledge database belongs to the memory service, as incidents and hosts belong to theirs; pgvector is
          # there before the service's first migration runs.
          systemd.services.postgresql-setup.script = lib.mkAfter ''
            psql -tAc "ALTER DATABASE ${database} OWNER TO memory"
            psql -d ${database} -qc "CREATE EXTENSION IF NOT EXISTS vector"
          '';

          # For the homelab map (modules/topology.nix).
          topology.self.services.postgresql = {
            name = "PostgreSQL";
            info = "local socket; databases incidents, hosts, ${database}";
            details.role.text = "The knowledge database: the memory service's truth and the index derived from every source (pgvector), with headroom for more domains.";
          };

          # promtool can't check a credentials file that only exists at runtime (sops), so only the syntax is checked.
          services.prometheus.checkConfig = lib.mkIf config.services.prometheus.enable "syntax-only";
        }
      ];
    };
}
