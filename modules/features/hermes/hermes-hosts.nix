# modules/features/hermes/hermes-hosts.nix
{ config, ... }:
let
  # The hosts Hermes may reach: the ones NetBird's CosmosAgentSSH policy opens to lugh (netbird-policies.nix).
  hostNames = config.cosmos.netbird.groups.CosmosWatched.members;
in
{
  # Hermes on the homelab's hosts: finding out what's wrong on any of them, and fixing it within the approvals the owner
  # set. Hermes itself is hermes.nix; this adds, on lugh:
  # - the hosts tool (agent-tools/hosts), its way onto every host's restricted account (base/hermes-remote.nix). Named
  #   checks and file reads always run; the decision model may approve other read-only commands and, twice a day per
  #   unit, a failed unit's restart; everything else waits for the owner. It runs as hermes-hosts, so Hermes never holds
  #   the key and can't write the record of approvals, whatever it does in its own shell;
  # - the incident log (agent-tools/incidents), a PostgreSQL database that Grafana reads too, where each problem's
  #   findings, commands and outcome are kept;
  # - the owner's two ways to answer a request: `hermes-approve` here, and buttons on Telegram (agent-tools/telegram).
  #
  # All of it was built for an agent on Pi, which was to replace Hermes until 2026-12-21, under names starting with pi.
  flake.modules.nixos.hermes-hosts =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      incidentsDb = "incidents";
      hostsDb = "hermes_hosts";
      # The owner's login on lugh, which may decide approvals.
      owner = "twins";
      psql = "${config.services.postgresql.package}/bin/psql";
      hostsSocket = "/run/hermes-hosts/hosts.sock";

      tool =
        name:
        pkgs.rustPlatform.buildRustPackage {
          pname = name;
          version = "0.1.0";
          src = ../agent-tools/${name};
          cargoLock.lockFile = ../agent-tools/${name}/Cargo.lock;
          meta.mainProgram = name;
        };
      incidents = tool "incidents";
      hosts = tool "hosts";
      telegram = tool "telegram";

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
        "--approver"
        "hermes-telegram"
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

      # The owner's answer to a request: `hermes-approve` lists those waiting, `hermes-approve 12` shows one and approves
      # it after a yes, `hermes-approve 12 deny` refuses it. It goes through decide() as the owner's own login, which
      # Hermes can't use.
      hermes-approve = pkgs.writeShellApplication {
        name = "hermes-approve";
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
              [[ $id =~ ^[0-9]+$ ]] || { echo "usage: hermes-approve [number [deny]]" >&2; exit 2; }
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
      # Hermes trusts both servers, so it doesn't ask again on top of the hosts tool's own approvals. The code profile
      # has neither (hermes.nix): it changes the repository, not the hosts.
      services.hermes-agent.mcpServers = {
        hosts = {
          command = lib.getExe pkgs.socat;
          args = [
            "STDIO"
            "UNIX-CONNECT:${hostsSocket}"
          ];
          # A root command waits up to 6 minutes for its host, and approval up to 10 for the owner.
          timeout = 700;
        };
        incidents = {
          command = lib.getExe incidents;
          args = [
            "--database"
            "host=/run/postgresql dbname=${incidentsDb}"
            "--memory"
            config.memory.url
          ];
        };
      };

      users.users = {
        hermes-hosts = {
          isSystemUser = true;
          group = "hermes-hosts";
          description = "Hermes' hosts tool (holds the key to hermes-diag)";
        };
        hermes-telegram = {
          isSystemUser = true;
          group = "hermes-telegram";
          description = "Hermes' approvals and incidents on Telegram";
        };
      };
      users.groups.hermes-hosts = { };
      users.groups.hermes-telegram = { };

      # Two of the keys in sops still have the names they got for the Pi agent.
      sops.secrets = {
        hermes-hosts-ssh-key = {
          sopsFile = ../../../secrets/${config.networking.hostName}.yaml;
          key = "pi-hosts-ssh-key";
          owner = "hermes-hosts";
          mode = "0400";
        };
      }
      //
        lib.mapAttrs
          (_: key: {
            sopsFile = ../../../secrets/common.yaml;
            inherit key;
            owner = "hermes-telegram";
            mode = "0400";
            restartUnits = [ "hermes-telegram.service" ];
          })
          {
            hermes-telegram-token = "telegram-bot-token";
            hermes-telegram-owner = "telegram-allowed-users";
            # The owner's group, as JSON ({"chat": its ID}). The bridge makes its topics there itself, so the bot is the
            # group's admin with the right to manage topics.
            hermes-telegram-chat = "pi-telegram-chat";
          };

      # One database per purpose on lugh's one server. Each tool, Grafana and the owner sign in as their own system
      # users over the local socket (peer), so nobody has a password, and Hermes can't sign in as the hosts tool to
      # approve its own requests.
      services.postgresql = {
        enable = true;
        ensureDatabases = [
          incidentsDb
          hostsDb
        ];
        ensureUsers = map (name: { inherit name; }) [
          "hermes"
          "hermes-hosts"
          "hermes-telegram"
          "grafana"
          owner
        ];
      };
      systemd.services = {
        postgresql-setup.script = lib.mkMerge [
          # The Pi agent's approvals and commands, under their new name, before the module makes an empty database for it.
          # That puts it ahead of the module's own wait for the server too, hence one here: an unanswered query would
          # look like nothing to rename.
          (lib.mkBefore ''
            until psql -tAc "SELECT 1" > /dev/null 2>&1; do
              systemctl is-active --quiet postgresql.service || exit 1
              sleep 0.1
            done
            if psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'pi_hosts'" | grep -q 1 &&
              ! psql -tAc "SELECT 1 FROM pg_database WHERE datname = '${hostsDb}'" | grep -q 1; then
              psql -tAc 'ALTER DATABASE pi_hosts RENAME TO "${hostsDb}"'
            fi
          '')
          # ensureDBOwnership needs a database named like its owner; these are named for what they hold. What the Pi
          # agent's roles made in them (tables, decide()) goes to Hermes' too; its roles are left with nothing.
          (lib.mkAfter ''
            take_over() {
              if psql -tAc "SELECT 1 FROM pg_roles WHERE rolname = '$2'" | grep -q 1; then
                psql -d "$1" -tAc "REASSIGN OWNED BY \"$2\" TO \"$3\""
              fi
              psql -tAc "ALTER DATABASE \"$1\" OWNER TO \"$3\""
            }
            take_over ${incidentsDb} pi hermes
            take_over ${hostsDb} pi-hosts hermes-hosts
          '')
        ];

        # The schemas, brought up to date at boot by the tools themselves, with the grants: Grafana reads both, the hosts
        # tool adds steps to incidents, the owner decides approvals. The tools do the same each time they start, but
        # this way both are ready, and checked, before Hermes uses them.
        hermes-incidents-schema = {
          description = "Hermes' incident log: schema and access";
          wantedBy = [ "multi-user.target" ];
          requires = [ "postgresql-setup.service" ];
          after = [ "postgresql-setup.service" ];
          serviceConfig = hardening // {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "hermes";
            Group = "hermes";
            ExecStart = lib.escapeShellArgs [
              (lib.getExe incidents)
              "--database"
              "host=/run/postgresql dbname=${incidentsDb}"
              "--reader"
              "grafana"
              "--reader"
              "hermes-telegram"
              "--writer"
              "hermes-hosts"
              "--migrate-only"
            ];
          };
        };
        hermes-hosts-schema = {
          description = "Hermes' hosts tool: schema and access";
          wantedBy = [ "multi-user.target" ];
          requires = [ "postgresql-setup.service" ];
          after = [ "postgresql-setup.service" ];
          serviceConfig = hardening // {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "hermes-hosts";
            Group = "hermes-hosts";
            ExecStart = lib.escapeShellArgs (hostsArgs ++ [ "--migrate-only" ]);
          };
        };

        # Hermes connects to its MCP servers as it starts, and the incident log exits without its database.
        hermes-agent = {
          after = [ "hermes-incidents-schema.service" ];
          wants = [ "hermes-incidents-schema.service" ];
        };
        hermes-backend = {
          after = [ "hermes-incidents-schema.service" ];
          wants = [ "hermes-incidents-schema.service" ];
        };

        # The hosts tool, one instance per connection on its socket.
        "hermes-hosts@" = {
          description = "Hermes' hosts tool";
          after = [ "hermes-hosts-schema.service" ];
          path = [ pkgs.openssh ];
          serviceConfig = hardening // {
            ExecStart = lib.escapeShellArgs (
              hostsArgs
              ++ [
                "--key"
                config.sops.secrets.hermes-hosts-ssh-key.path
              ]
            );
            StandardInput = "socket";
            StandardOutput = "socket";
            StandardError = "journal";
            User = "hermes-hosts";
            Group = "hermes-hosts";
          };
        };

        # The Telegram bridge, the only holder of the bot's token, in the owner's group: a topic per incident, the other
        # requests in an approvals topic, each request with Approve and Deny buttons, answered through decide() as its
        # own login. Long polling, so nothing listens on the internet.
        hermes-telegram = {
          description = "Hermes' approvals and incidents on Telegram";
          wantedBy = [ "multi-user.target" ];
          after = [
            "network-online.target"
            "hermes-hosts-schema.service"
            "hermes-incidents-schema.service"
          ];
          wants = [ "network-online.target" ];
          serviceConfig = hardening // {
            # Its place in the group from when it was pi-telegram, so it keeps using the topics it made. As root (+):
            # the old folder belongs to a user that is gone.
            ExecStartPre = "+${pkgs.writeShellScript "hermes-telegram-state" ''
              old=/var/lib/pi-telegram/state.json
              new=/var/lib/hermes-telegram/state.json
              if [ -e "$old" ] && [ ! -e "$new" ]; then
                ${pkgs.coreutils}/bin/install -o hermes-telegram -g hermes-telegram -m 0600 "$old" "$new"
              fi
            ''}";
            ExecStart = lib.escapeShellArgs (
              [
                (lib.getExe telegram)
                "--token-file"
                config.sops.secrets.hermes-telegram-token.path
                "--owner-file"
                config.sops.secrets.hermes-telegram-owner.path
                "--chat-file"
                config.sops.secrets.hermes-telegram-chat.path
                "--database"
                "host=/run/postgresql dbname=${hostsDb}"
                "--incidents"
                "host=/run/postgresql dbname=${incidentsDb}"
              ]
              ++ lib.optionals config.netbirdManagement.telegram [
                "--netbird-socket"
                "/run/netbird-approval/approval.sock"
              ]
            );
            User = "hermes-telegram";
            Group = "hermes-telegram";
            StateDirectory = "hermes-telegram";
            Restart = "always";
            RestartSec = 10;
          };
        };
      };

      # Only Hermes may open it: Hermes reaches the hosts through the tool and can't read the key it holds.
      systemd.sockets.hermes-hosts = {
        description = "Hermes' hosts tool";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ hostsSocket ];
        socketConfig = {
          Accept = true;
          SocketUser = "hermes";
          SocketGroup = "hermes";
          SocketMode = "0600";
        };
      };

      environment.systemPackages = [ hermes-approve ];

      monitor.units = [
        "hermes-incidents-schema"
        "hermes-hosts-schema"
        "hermes-telegram"
      ];
    };
}
