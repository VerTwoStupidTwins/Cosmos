# modules/features/pi-xe.nix
# Only this fixed, input-free sampler may read system-wide Xe engine counters.
let
  sampler =
    pkgs:
    pkgs.runCommandCC "cosmos-xe-sample" { } ''
      mkdir -p "$out/bin"
      cp ${./pi-xe/sample.c} sample.c
      cp ${./pi-xe/test.c} test.c
      $CC -O2 -Wall -Wextra -Werror -isystem ${pkgs.linuxHeaders}/include test.c -o test-sampler
      ./test-sampler
      $CC -O2 -Wall -Wextra -Werror -isystem ${pkgs.linuxHeaders}/include sample.c -o "$out/bin/cosmos-xe-sample"
    '';
in
{
  perSystem = { pkgs, ... }: { packages.pi-xe = sampler pkgs; };
  flake.modules.nixos.pi-xe =
    { pkgs, ... }:
    {
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "cosmos-xe" ''
          exec ${pkgs.socat}/bin/socat -u UNIX-CONNECT:/run/hermes-xe.sock STDOUT
        '')
      ];
      systemd.sockets.hermes-xe = {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/hermes-xe.sock" ];
        socketConfig = {
          Accept = true;
          SocketGroup = "hermes-run";
          SocketMode = "0660";
          MaxConnections = 2;
          RemoveOnStop = true;
        };
      };
      systemd.services."hermes-xe@" = {
        serviceConfig = {
          ExecStart = "${sampler pkgs}/bin/cosmos-xe-sample";
          StandardInput = "socket";
          StandardOutput = "socket";
          StandardError = "journal";
          DynamicUser = true;
          SupplementaryGroups = [ "render" ];
          CapabilityBoundingSet = [ "CAP_PERFMON" ];
          AmbientCapabilities = [ "CAP_PERFMON" ];
          DevicePolicy = "closed";
          DeviceAllow = [ "/dev/dri/renderD128 r" ];
          NoNewPrivileges = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          ProtectKernelTunables = true;
          ProtectControlGroups = true;
          PrivateNetwork = true;
          PrivateTmp = true;
          RestrictAddressFamilies = [ "AF_UNIX" ];
          SystemCallFilter = [ "~connect" ];
          MemoryMax = "32M";
          TasksMax = 2;
          RuntimeMaxSec = 8;
        };
      };
    };
}
