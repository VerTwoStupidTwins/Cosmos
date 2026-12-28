# modules/features/pi-broker.nix
# Keep the existing remote key outside Pi. A separate service decides each named check.
{ config, ... }:
let
  # Nisaba's xe hwmon path and lspci both identify 03:00.0 as the B50 (8086:e212).
  # Recheck this mapping after moving cards. Never apply it to another PCI slot.
  sensorDevices.nisaba.xe-pci-0300 = "Intel Arc Pro B50 discrete GPU";
  targets = builtins.mapAttrs (host: _: {
    address = config.cosmos.netbird.peers.${host}.ip;
    sensorDevices = sensorDevices.${host} or { };
    inherit (config.cosmos.inventory.${host}) description;
  }) config.cosmos.hostKeys;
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
      audit = config.systemd.services.pi-roam.environment.HERMES_TOOL_MODE == "audit";
      credentials = {
        token = "telegram-bot-token";
        owner = "telegram-allowed-users";
        chat = "pi-telegram-chat";
      };
    in
    {
      users.groups.hermes-decisions = { };
      users.groups.hermes-wake = { };
      users.users.hermes-telegram = {
        isSystemUser = true;
        group = "hermes-wake";
      };
      systemd.services.pi-roam.serviceConfig.SupplementaryGroups = [ "hermes-decisions" ];
      sops.secrets = lib.mapAttrs' (
        name: keyName:
        lib.nameValuePair "hermes-telegram-${name}" {
          key = keyName;
          sopsFile = ../../secrets/common.yaml;
          restartUnits = [ "hermes-telegram.service" ];
        }
      ) credentials;
      systemd.services.hermes-telegram = {
        description = "Telegram decisions for Hermes diagnostics";
        wantedBy = lib.optional audit "multi-user.target";
        wants = [ "network-online.target" ];
        after = [
          "hermes-diagnostics.socket"
          "network-online.target"
        ];
        requires = [ "hermes-diagnostics.socket" ];
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 -I ${./pi-broker/telegram_bridge.py}";
          LoadCredential = lib.mapAttrsToList (
            name: _: "${name}:${config.sops.secrets."hermes-telegram-${name}".path}"
          ) credentials;
          User = "hermes-telegram";
          Group = "hermes-wake";
          SupplementaryGroups = [ "hermes-decisions" ];
          RuntimeDirectory = "hermes-telegram";
          RuntimeDirectoryMode = "0710";
          RuntimeDirectoryPreserve = "restart";
          UMask = "0077";
          Restart = "on-failure";
          RestartSec = 10;
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          CapabilityBoundingSet = "";
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_INET"
            "AF_INET6"
          ];
        };
      };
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
          SocketGroup = if audit then "hermes-decisions" else "root";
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
            (pkgs.writeText "hermes-targets.json" (builtins.toJSON targets))
            key
          ];
          User = "hermes-hosts";
          Group = "hermes-hosts";
          SupplementaryGroups = [ "hermes-wake" ];
          StandardInput = "socket";
          StandardOutput = "journal";
          StandardError = "journal";
          SyslogIdentifier = "hermes-broker";
          UMask = "0077";
          # Klein may need three minutes to finish a single image.
          RuntimeMaxSec = 210;
          StateDirectory = "hermes-approvals";
          StateDirectoryMode = "0700";
          LimitFSIZE = "64M";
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
          IPAddressAllow = map (target: target.address) (builtins.attrValues targets);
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
