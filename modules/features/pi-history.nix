# modules/features/pi-history.nix
# Keep transcript inspection on the owner's SSH account without sharing Pi's home or server socket.
{
  flake.modules.nixos.pi-history =
    { pkgs, ... }:
    let
      program = "${pkgs.python3}/bin/python3 -I ${./pi-history/history.py}";
    in
    {
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "hermes-history" ''
          exec ${program} "$@"
        '')
      ];
      systemd.sockets.hermes-history = {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/hermes-history.sock" ];
        socketConfig = {
          Accept = true;
          SocketUser = "twins";
          SocketMode = "0600";
          MaxConnections = 2;
          RemoveOnStop = true;
        };
      };
      systemd.services."hermes-history@" = {
        serviceConfig = {
          ExecStart = "${program} --serve";
          StandardInput = "socket";
          StandardOutput = "null";
          User = "pi-roam";
          Group = "pi-roam";
          UMask = "0077";
          RuntimeMaxSec = 15;
          MemoryMax = "192M";
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          TemporaryFileSystem = [ "/tmp:rw,nosuid,nodev,noexec,size=80M,mode=1777" ];
          PrivateDevices = true;
          PrivateNetwork = true;
          CapabilityBoundingSet = "";
          RestrictAddressFamilies = [ "AF_UNIX" ];
          # The accepted socket is sufficient. No connections to Pi or other local services.
          SystemCallFilter = [ "~connect" ];
        };
      };
    };

  perSystem = { pkgs, ... }: {
    checks.pi-history = pkgs.runCommand "pi-history-test" { } ''
      cp -r ${./pi-history} history
      cd history
      ${pkgs.python3}/bin/python3 -B -m unittest -v
      touch "$out"
    '';
  };
}
