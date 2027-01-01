# modules/features/pi-cosmos.nix
# A separate account owns the proposed edits so Pi cannot alter a saved diff.
{
  flake.modules.nixos.pi-roam =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      name = "hermes-cosmos";
      forgejo = config.services.forgejo;
      tokenDir = "/var/lib/hermes-forgejo";
      enabled = config.systemd.services.pi-roam.environment.HERMES_TOOL_MODE == "audit";
      tools = with pkgs; [
        git
        bash
        nixfmt
        deadnix
      ];
    in
    {
      users.groups.hermes-cosmos = { };
      users.users.hermes-cosmos = {
        isSystemUser = true;
        group = name;
      };
      systemd.sockets.hermes-cosmos = lib.mkIf enabled {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/hermes-cosmos.sock" ];
        socketConfig = {
          Accept = true;
          SocketGroup = "pi-roam";
          SocketMode = "0660";
          MaxConnections = 3;
          RemoveOnStop = true;
        };
      };
      # The verifier answers only whether a specific recent human message exists.
      # The checkout account has no access to the general transcript socket.
      systemd.sockets.hermes-cosmos-turn = lib.mkIf enabled {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/hermes-cosmos-turn.sock" ];
        socketConfig = {
          Accept = true;
          SocketUser = name;
          SocketMode = "0600";
          MaxConnections = 2;
          RemoveOnStop = true;
        };
      };
      systemd.services."hermes-cosmos-turn@" = {
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 -I ${./pi-history/history.py} --verify";
          User = "pi-roam";
          StandardInput = "socket";
          StandardOutput = "null";
          PrivateNetwork = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          NoNewPrivileges = true;
          RuntimeMaxSec = 15;
          MemoryMax = "192M";
          CapabilityBoundingSet = "";
          SystemCallFilter = [ "~connect" ];
        };
      };
      # Reuse the original bot account and token. Only Forgejo owns the persistent
      # file now that the old Hermes group is gone. PID 1 supplies the private copy.
      systemd.tmpfiles.rules = [
        "d /var/lib/hermes-cosmos 0700 hermes-cosmos hermes-cosmos 2d"
        "d ${tokenDir} 0700 ${forgejo.user} ${forgejo.group} -"
      ];
      systemd.services.forgejo-hermes-account = {
        description = "Provision the Hermes Forgejo account and preserve its token";
        wantedBy = lib.optional enabled "multi-user.target";
        requires = [ "forgejo.service" ];
        after = [ "forgejo.service" ];
        partOf = [ "forgejo.service" ];
        environment = {
          inherit (config.systemd.services.forgejo.environment)
            USER
            HOME
            FORGEJO_WORK_DIR
            FORGEJO_CUSTOM
            ;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = forgejo.user;
          Group = forgejo.group;
          WorkingDirectory = tokenDir;
          UMask = "0077";
          StandardOutput = "null";
          NoNewPrivileges = true;
        };
        script =
          let
            exe = lib.getExe forgejo.package;
          in
          ''
            set -euo pipefail
            users=$(${exe} admin user list)
            if ! ${lib.getExe pkgs.gawk} '$2 == "hermes" { found = 1 } END { exit !found }' <<< "$users"; then
              ${exe} admin user create --username hermes --fullname Hermes \
                --email hermes@git.gatica.one --random-password --must-change-password=false
            fi
            if [ -s token ]; then
              chmod 0600 token
            else
              tmp=$(mktemp .token.XXXXXXXX)
              trap 'rm -f "$tmp"' EXIT
              ${exe} admin user generate-access-token --username hermes \
                --token-name "hermes-$(date +%s)" --scopes write:repository,write:issue,read:user --raw > "$tmp"
              test -s "$tmp"
              mv "$tmp" token
            fi
          '';
      };
      systemd.services."hermes-cosmos@" = {
        requires = [ "forgejo-hermes-account.service" ];
        after = [ "forgejo-hermes-account.service" ];
        path = tools ++ [ config.nix.package ];
        environment = {
          GIT_TERMINAL_PROMPT = "0";
          GIT_CONFIG_NOSYSTEM = "1";
          GIT_CONFIG_GLOBAL = "/dev/null";
          HOME = "/tmp";
        };
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 -I ${./pi-cosmos/workspace.py}";
          User = name;
          Group = name;
          StateDirectory = name;
          LoadCredential = [ "forgejo:${tokenDir}/token" ];
          StateDirectoryMode = "0700";
          StandardInput = "socket";
          StandardOutput = "null";
          StandardError = "journal";
          UMask = "0077";
          RuntimeMaxSec = 420;
          MemoryMax = "1G";
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateDevices = true;
          PrivateTmp = true;
          CapabilityBoundingSet = "";
        };
      };
      backup.exclude = [
        "/var/lib/hermes-cosmos"
        tokenDir
      ];
    };
  perSystem = { pkgs, ... }: {
    checks.pi-cosmos =
      pkgs.runCommand "pi-cosmos-test"
        {
          nativeBuildInputs = with pkgs; [
            git
            bash
            nixfmt
            deadnix
            python3
          ];
        }
        ''
          export HOME="$TMPDIR"
          cp -r ${./pi-cosmos} workspace
          cd workspace
          python3 -B -m unittest -v
          touch "$out"
        '';
  };
}
