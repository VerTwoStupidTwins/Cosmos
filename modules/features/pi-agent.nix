# modules/features/pi-agent.nix
{
  # The homelab agent built on Pi (named Hermes where the owner meets it: Telegram, pull requests), on lugh beside the
  # older Hermes until it replaces it; until then everything here is named pi so the two never share a user, unit or
  # folder. Its job is the homelab's health: it watches, investigates, fixes in pull requests, and acts on hosts only
  # within the approvals the owner set (the decision model alone for a short list, the owner for the rest).
  #
  # Built in parts. Part 1, here: its user, and its incident log, a PostgreSQL database on lugh's server that the
  # incidents tool (agent-tools/incidents) keeps and Grafana reads.
  flake.modules.nixos.pi-agent =
    {
      lib,
      pkgs,
      ...
    }:
    let
      stateDir = "/var/lib/pi";
      database = "incidents";

      # The incident log as an MCP server: open, record steps, close (its summary into memory), search past ones.
      incidents = pkgs.rustPlatform.buildRustPackage {
        pname = "incidents";
        version = "0.1.0";
        src = ./agent-tools/incidents;
        cargoLock.lockFile = ./agent-tools/incidents/Cargo.lock;
        meta.mainProgram = "incidents";
      };
    in
    {
      users.users.pi = {
        isSystemUser = true;
        group = "pi";
        home = stateDir;
        createHome = true;
        description = "The homelab agent (Pi)";
      };
      users.groups.pi = { };

      # One database per purpose on lugh's one server. The tool and Grafana sign in as their own system users over
      # the local socket (peer), so neither has a password.
      services.postgresql = {
        enable = true;
        ensureDatabases = [ database ];
        ensureUsers = [
          { name = "pi"; }
          { name = "grafana"; }
        ];
      };
      # ensureDBOwnership needs a database named like its owner; this one is named for what it holds.
      systemd.services.postgresql-setup.script = lib.mkAfter ''
        psql -tAc 'ALTER DATABASE "${database}" OWNER TO "pi";'
      '';

      # The schema, brought up to date at boot by the tool itself, and Grafana allowed to read it. The agent's own
      # runs do the same, but this way the log is ready, and checked, before any of them.
      systemd.services.pi-incidents-schema = {
        description = "The homelab agent's incident log: schema and Grafana's read access";
        wantedBy = [ "multi-user.target" ];
        requires = [ "postgresql-setup.service" ];
        after = [ "postgresql-setup.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "pi";
          Group = "pi";
          ExecStart = lib.escapeShellArgs [
            (lib.getExe incidents)
            "--database"
            "host=/run/postgresql dbname=${database}"
            "--reader"
            "grafana"
            "--migrate-only"
          ];
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
        };
      };

      monitor.units = [ "pi-incidents-schema" ];
    };
}
