# modules/features/pi-broker.nix
# Keep the existing remote key outside Pi. A separate service decides each named check.
{ config, ... }:
let
  target = config.cosmos.netbird.peers.nabu.ip;
in
{
  flake.modules.nixos.pi-broker =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      key = config.sops.secrets.hermes-hosts-ssh-key.path;
    in
    {
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "hermes-approval" ''
          exec ${pkgs.python3}/bin/python3 -I ${./pi-broker/approval.py} "$@"
        '')
      ];
      # Shared across accepted connections, discarded on reboot.
      systemd.tmpfiles.rules = [ "d /run/hermes-approvals 0700 hermes-hosts hermes-hosts -" ];
      systemd.sockets.hermes-diagnostics = {
        description = "Private Hermes host checks";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/hermes-diagnostics.sock" ];
        socketConfig = {
          Accept = true;
          SocketUser = "root";
          SocketGroup =
            if config.systemd.services.pi-roam.environment.HERMES_TOOL_MODE == "audit" then
              "pi-roam"
            else
              "root";
          SocketMode = "0660";
          MaxConnections = 4;
          RemoveOnStop = true;
        };
      };
      systemd.services."hermes-diagnostics@" = {
        description = "Authorize one Hermes diagnostic";
        path = [ pkgs.openssh ];
        serviceConfig = {
          ExecStart = lib.escapeShellArgs [
            "${pkgs.python3}/bin/python3"
            "-I"
            "${./pi-broker/broker.py}"
            target
            key
          ];
          User = "hermes-hosts";
          Group = "hermes-hosts";
          StandardInput = "socket";
          StandardOutput = "journal";
          StandardError = "journal";
          SyslogIdentifier = "hermes-broker";
          UMask = "0077";
          RuntimeMaxSec = 26;
          LimitFSIZE = 262144;
          MemoryMax = "128M";
          TasksMax = 8;
          ReadWritePaths = [ "/run/hermes-approvals" ];
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          CapabilityBoundingSet = "";
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_INET"
          ];
          IPAddressDeny = "any";
          IPAddressAllow = [ target ];
        };
      };
    };
  perSystem = { pkgs, ... }: {
    checks.pi-broker = pkgs.runCommand "pi-broker-test" { } ''
      cp -r ${./pi-broker} broker
      cd broker
      ${pkgs.python3}/bin/python3 -B -m unittest -v
      touch "$out"
    '';
  };
}
