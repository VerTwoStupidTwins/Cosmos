# modules/features/networking/netbird-management.nix
# Only the owner invokes the writer on lugh.
{
  agentTools,
  config,
  lib,
  ...
}:
let
  declared = builtins.toJSON config.cosmos.netbird;
  tools =
    pkgs:
    let
      declaration = pkgs.writeText "netbird-declared.json" declared;
      manager = "${lib.getExe pkgs.python3} -I -B ${./netbird-management/manager.py} ${declaration}";
      server = (agentTools pkgs).netbird;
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

  flake.modules.nixos.netbird-writer =
    { config, pkgs, ... }:
    let
      t = tools pkgs;
    in
    {
      options.netbirdManagement.enable = lib.mkEnableOption "owner-approved writes on lugh";
      config = {
        sops.secrets.netbird-api-token = {
          sopsFile = ../../../secrets/common.yaml;
          owner = "root";
          mode = "0400";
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
        };
      };
    };
}
