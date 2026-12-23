# modules/features/networking/netbird-management.nix
# Neither Hermes nor Telegram can read the credential that the approved writer uses on lugh.
{ config, lib, ... }:
let
  declared = builtins.toJSON config.cosmos.netbird;
  tools =
    pkgs:
    let
      declaration = pkgs.writeText "netbird-declared.json" declared;
      manager = "${lib.getExe pkgs.python3} -I -B ${./netbird-management/manager.py} ${declaration}";
      server = pkgs.rustPlatform.buildRustPackage {
        pname = "netbird";
        version = "0.1.0";
        src = ../agent-tools/netbird;
        cargoLock.lockFile = ../agent-tools/netbird/Cargo.lock;
        meta.mainProgram = "netbird";
      };
      preview = pkgs.writeShellScript "netbird-preview" ''
        case "$1" in
          validate|plan) exec ${manager} "$1" "$2" ;;
          *) exit 2 ;;
        esac
      '';
    in
    {
      inherit server manager declaration;
      mcp = token: {
        command = lib.getExe server;
        args = [
          "--token-file"
          token
          "--declared"
          (toString declaration)
          "--planner"
          (toString preview)
        ];
      };
      plan = pkgs.writeShellApplication {
        name = "netbird-plan";
        text = ''
          token=/run/secrets/netbird-api-token
          if [[ ! -r "$token" ]]; then token=/run/secrets/netbird-api-token-hermes; fi
          exec ${manager} plan "$token"
        '';
      };
    };
in
{
  perSystem =
    { pkgs, ... }:
    let
      t = tools pkgs;
    in
    {
      packages.netbird-plan = t.plan;
      packages.netbird-mcp = t.server;
      checks.netbird-management = pkgs.runCommand "netbird-management-tests" { } ''
        ${t.manager} validate
        ${lib.getExe pkgs.python3} -B ${./netbird-management}/test_mcp.py \
          ${lib.getExe t.server} ${lib.escapeShellArgs (t.mcp "/dev/null").args}
        ${lib.getExe pkgs.python3} -B ${./netbird-management}/test_manager.py
        ${lib.getExe pkgs.python3} -B ${./netbird-management}/test_broker.py
        touch "$out"
      '';
    };

  flake.modules.nixos.netbird-api = { config, pkgs, ... }: {
    environment.systemPackages = [ (tools pkgs).plan ];
    home-manager.sharedModules = [
      {
        programs.mcp.servers.netbird = (tools pkgs).mcp config.sops.secrets.netbird-api-token.path;
      }
    ];
  };

  flake.modules.nixos.hermes =
    { config, pkgs, ... }:
    let
      t = tools pkgs;
      enabled = config.netbirdManagement.telegram;
      mcp = t.mcp config.sops.secrets.netbird-api-token-hermes.path;
    in
    {
      options.netbirdManagement.telegram = lib.mkEnableOption "NetBird approvals through the Hermes Telegram bridge";
      options.netbirdManagement.enable = lib.mkEnableOption "owner-approved writes on lugh";
      config = {
        assertions = [
          {
            assertion =
              !enabled
              || (config.netbirdManagement.enable && config.systemd.services.hermes-telegram.enable or false);
            message = "Telegram approvals need the NetBird writer and Hermes Telegram bridge.";
          }
        ];
        services.hermes-agent.mcpServers.netbird =
          mcp
          // lib.optionalAttrs enabled {
            args = mcp.args ++ [
              "--approval-socket"
              "/run/netbird-approval/approval.sock"
            ];
            timeout = 540;
          };
        users.groups.netbird-approval = lib.mkIf enabled {
          members = [
            "hermes"
            "hermes-telegram"
          ];
        };
        systemd.services.netbird-approval = lib.mkIf enabled {
          description = "NetBird changes approved by the owner through Telegram";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = {
            DynamicUser = true;
            User = "netbird-writer";
            Group = "netbird-approval";
            RuntimeDirectory = "netbird-approval";
            RuntimeDirectoryMode = "0750";
            UMask = "0077";
            ExecStart = "${lib.getExe pkgs.python3} -I -B ${./netbird-management}/broker.py ${t.declaration}";
            LoadCredential = "manager:${config.sops.secrets.netbird-manager-token.path}";
            Restart = "on-failure";
            RestartSec = 5;
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_INET"
              "AF_INET6"
            ];
            CapabilityBoundingSet = "";
            LimitCORE = 0;
          };
        };
        environment.systemPackages = [
          t.plan
        ]
        ++ lib.optional config.netbirdManagement.enable (
          pkgs.writeShellApplication {
            name = "netbird-apply";
            text = ''
              if [[ "$EUID" != 0 || "$#" != 1 || ! "$1" =~ ^[a-f0-9]{64}$ ]]; then
                echo 'Usage: sudo netbird-apply PLAN_FINGERPRINT' >&2
                exit 2
              fi
              exec ${t.manager} apply ${config.sops.secrets.netbird-manager-token.path} "$1"
            '';
          }
        );
        sops.secrets.netbird-manager-token = lib.mkIf config.netbirdManagement.enable {
          sopsFile = ../../../secrets/lugh.yaml;
          owner = "root";
          mode = "0400";
          restartUnits = lib.optional enabled "netbird-approval.service";
        };
      };
    };
}
