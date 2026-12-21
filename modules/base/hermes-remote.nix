# modules/base/hermes-remote.nix
# What Hermes (features/hermes-hosts.nix) may do on every host, for diagnosis and the fixes it is allowed:
#
# - hermes-diag: the SSH account it logs in as, from lugh only, with one key that only lugh's hosts tool holds. Its
#   forced command (hermes-remote) passes one request to the root helper and runs nothing itself: no shell, no
#   forwarding.
# - hermes-remote-root: the helper, as root, one instance per request. It runs named checks and approved commands as
#   hermes-run, reads files under /etc and /var/lib (secrets refused, redacted out of everything), and does the root
#   actions the hosts tool asks for once they are approved (agent-tools/hermes-remote).
# - hermes-run: who checks and approved commands run as. It may read the journal and nothing privileged, and can't
#   reach the helper's socket, so no command can climb back to root.
#
# sudo is for wheel only on every host (security.nix), hence a socket rather than sudo rules.
{ config, ... }:
let
  # The hosts tool's key. Its private half is in secrets/lugh.yaml, still as pi-hosts-ssh-key: it was made for the Pi
  # agent.
  hostsKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINqbkqCi5puEgCK6Oq8Hw2sg0UIoGCsB8Fw8IGYLcURt hermes-hosts@lugh";
  # It connects over NetBird (CosmosAgentSSH: CosmosInfra to CosmosWatched, TCP 22), so it arrives from lugh's
  # NetBird address.
  lughAddress = config.cosmos.netbird.peers.lugh.ip;
in
{
  flake.modules.nixos.base =
    { lib, pkgs, ... }:
    let
      hermes-remote = pkgs.rustPlatform.buildRustPackage {
        pname = "hermes-remote";
        version = "0.1.0";
        src = ../features/agent-tools/hermes-remote;
        cargoLock.lockFile = ../features/agent-tools/hermes-remote/Cargo.lock;
        meta.mainProgram = "hermes-remote";
      };
    in
    {
      users.users.hermes-diag = {
        isSystemUser = true;
        group = "hermes-diag";
        description = "Hermes' SSH account (requests to hermes-remote-root only)";
        # sshd runs the forced command through the account's shell, so it needs a real one; the command is fixed.
        shell = pkgs.bashInteractive;
        openssh.authorizedKeys.keys = [
          ''restrict,from="${lughAddress}",command="${lib.getExe hermes-remote}" ${hostsKey}''
        ];
      };
      users.groups.hermes-diag = { };

      users.users.hermes-run = {
        isSystemUser = true;
        group = "hermes-run";
        extraGroups = [ "systemd-journal" ];
        description = "Hermes' checks and approved commands";
      };
      users.groups.hermes-run = { };

      systemd.sockets.hermes-remote-root = {
        description = "Hermes' requests, from hermes-diag";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/hermes-remote/root.sock" ];
        socketConfig = {
          Accept = true;
          SocketUser = "root";
          SocketGroup = "hermes-diag";
          SocketMode = "0660";
          # A request is one short exchange; this many at once means something is looping.
          MaxConnections = 8;
        };
      };
      systemd.services."hermes-remote-root@" = {
        description = "Hermes' request, checked and carried out";
        serviceConfig = {
          ExecStart = "${lib.getExe hermes-remote} --root";
          StandardInput = "socket";
          StandardOutput = "socket";
          StandardError = "journal";
          SyslogIdentifier = "hermes-remote";
          # The longest a root command may run (hermes-remote's ROOT_TIME), and a margin.
          RuntimeMaxSec = 330;
        };
      };
    };
}
