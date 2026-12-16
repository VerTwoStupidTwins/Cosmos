# modules/features/pi-agent.nix
{ config, ... }:
let
  # Every host has the agent's restricted account (base/pi-remote.nix).
  hostNames = builtins.attrNames config.cosmos.hostKeys;
in
{
  # The homelab agent built on Pi (named Hermes where the owner meets it: Telegram, pull requests), on lugh beside the
  # older Hermes until it replaces it; until then everything here is named pi so the two never share a user, unit or
  # folder. Its job is the homelab's health: it watches, investigates, fixes in pull requests, and acts on hosts only
  # within the approvals the owner set (the decision model alone for a short list, the owner for the rest).
  #
  # Built in parts. So far:
  # - its user, and its incident log, a PostgreSQL database that the incidents tool (agent-tools/incidents) keeps and
  #   Grafana reads;
  # - the hosts tool (agent-tools/hosts), its way onto every host with the approval ladder, run as pi-hosts so the
  #   agent never holds the key, with its own database of approvals and commands that the agent can't write; and
  #   pi-approve, the owner's way to answer a request until the chat does it.
  flake.modules.nixos.pi-agent =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      stateDir = "/var/lib/pi";
      incidentsDb = "incidents";
      hostsDb = "pi_hosts";
      # The owner's login on lugh, which may decide approvals.
      owner = "twins";
      psql = "${config.services.postgresql.package}/bin/psql";

      tool =
        name:
        pkgs.rustPlatform.buildRustPackage {
          pname = name;
          version = "0.1.0";
          src = ./agent-tools/${name};
          cargoLock.lockFile = ./agent-tools/${name}/Cargo.lock;
          meta.mainProgram = name;
        };
      # The incident log as an MCP server: open, record steps, close (its summary into memory), search past ones.
      incidents = tool "incidents";
      hosts = tool "hosts";

      hostsArgs = [
        (lib.getExe hosts)
        "--database"
        "host=/run/postgresql dbname=${hostsDb}"
        "--incidents"
        "host=/run/postgresql dbname=${incidentsDb}"
        "--reader"
        "grafana"
        "--approver"
        owner
      ]
      ++ lib.concatMap (host: [
        "--host"
        host
      ]) hostNames;

      hardening = {
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };

      # The owner's answer to a request: `pi-approve` lists those waiting, `pi-approve 12` shows one and approves it
      # after a yes, `pi-approve 12 deny` refuses it. It goes through decide() as the owner's own login, which the
      # agent can't use.
      pi-approve = pkgs.writeShellApplication {
        name = "pi-approve";
        text = ''
          db=(${psql} -X -q -h /run/postgresql -d ${hostsDb})
          case "''${1:-}" in
            "" | list)
              "''${db[@]}" -c "SELECT id AS \"#\", to_char(asked_at, 'MM-DD HH24:MI') AS asked, host, kind, command,
                why, decision AS model FROM approvals WHERE status = 'pending' AND asked_at > now() - interval '24 hours'
                ORDER BY id"
              ;;
            *)
              id=$1
              [[ $id =~ ^[0-9]+$ ]] || { echo "usage: pi-approve [number [deny]]" >&2; exit 2; }
              approve=true
              [[ ''${2:-} == deny ]] && approve=false
              "''${db[@]}" -x -c "SELECT id, host, kind, command, why, decision AS model, incident_id AS incident,
                status FROM approvals WHERE id = $id"
              if [[ $approve == true ]]; then
                read -rp "Approve #$id? [y/N] " answer
                [[ $answer == [yY]* ]] || exit 1
              fi
              "''${db[@]}" -tA -c "SELECT decide($id, $approve)"
              ;;
          esac
        '';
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

      users.users.pi-hosts = {
        isSystemUser = true;
        group = "pi-hosts";
        description = "The homelab agent's hosts tool (holds the key to pi-diag)";
      };
      users.groups.pi-hosts = { };

      sops.secrets.pi-hosts-ssh-key = {
        sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        owner = "pi-hosts";
        mode = "0400";
      };

      # One database per purpose on lugh's one server. Each tool, Grafana and the owner sign in as their own system
      # users over the local socket (peer), so nobody has a password, and the agent (pi) can't sign in as the hosts
      # tool to approve its own requests.
      services.postgresql = {
        enable = true;
        ensureDatabases = [
          incidentsDb
          hostsDb
        ];
        ensureUsers = [
          { name = "pi"; }
          { name = "pi-hosts"; }
          { name = "grafana"; }
          { name = owner; }
        ];
      };
      # ensureDBOwnership needs a database named like its owner; these are named for what they hold.
      systemd.services.postgresql-setup.script = lib.mkAfter ''
        psql -tAc 'ALTER DATABASE "${incidentsDb}" OWNER TO "pi";'
        psql -tAc 'ALTER DATABASE "${hostsDb}" OWNER TO "pi-hosts";'
      '';

      # The schemas, brought up to date at boot by the tools themselves, with the grants: Grafana reads both, the
      # hosts tool adds steps to incidents, the owner decides approvals. The tools do the same each time they start,
      # but this way both are ready, and checked, before the agent uses them.
      systemd.services.pi-incidents-schema = {
        description = "The homelab agent's incident log: schema and access";
        wantedBy = [ "multi-user.target" ];
        requires = [ "postgresql-setup.service" ];
        after = [ "postgresql-setup.service" ];
        serviceConfig = hardening // {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "pi";
          Group = "pi";
          ExecStart = lib.escapeShellArgs [
            (lib.getExe incidents)
            "--database"
            "host=/run/postgresql dbname=${incidentsDb}"
            "--reader"
            "grafana"
            "--writer"
            "pi-hosts"
            "--migrate-only"
          ];
        };
      };
      systemd.services.pi-hosts-schema = {
        description = "The homelab agent's hosts tool: schema and access";
        wantedBy = [ "multi-user.target" ];
        requires = [ "postgresql-setup.service" ];
        after = [ "postgresql-setup.service" ];
        serviceConfig = hardening // {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "pi-hosts";
          Group = "pi-hosts";
          ExecStart = lib.escapeShellArgs (hostsArgs ++ [ "--migrate-only" ]);
        };
      };

      # The hosts tool, one instance per connection on its socket, which only the agent (pi) may open: the agent
      # reaches the hosts through it and can't read the key it holds.
      systemd.sockets.pi-hosts = {
        description = "The homelab agent's hosts tool";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/pi-hosts/hosts.sock" ];
        socketConfig = {
          Accept = true;
          SocketUser = "pi";
          SocketGroup = "pi";
          SocketMode = "0600";
        };
      };
      systemd.services."pi-hosts@" = {
        description = "The homelab agent's hosts tool";
        after = [ "pi-hosts-schema.service" ];
        path = [ pkgs.openssh ];
        serviceConfig = hardening // {
          ExecStart = lib.escapeShellArgs (
            hostsArgs
            ++ [
              "--key"
              config.sops.secrets.pi-hosts-ssh-key.path
            ]
          );
          StandardInput = "socket";
          StandardOutput = "socket";
          StandardError = "journal";
          User = "pi-hosts";
          Group = "pi-hosts";
        };
      };

      environment.systemPackages = [ pi-approve ];

      monitor.units = [
        "pi-incidents-schema"
        "pi-hosts-schema"
      ];
    };
}
