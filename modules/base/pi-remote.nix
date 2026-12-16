# modules/base/pi-remote.nix
# What the homelab agent (pi-agent.nix) may do on every host, for diagnosis and the fixes it is allowed:
#
# - pi-diag: the SSH account it logs in as, from lugh only, with one key that only lugh's hosts tool holds. Its
#   forced command (pi-remote) passes one request to the root helper and runs nothing itself: no shell, no
#   forwarding.
# - pi-remote-root: the helper, as root, one instance per request. It runs named checks and approved commands as
#   pi-run, reads files under /etc and /var/lib (secrets refused, redacted out of everything), and does the root
#   actions the hosts tool asks for once they are approved (agent-tools/pi-remote).
# - pi-run: who checks and approved commands run as. It may read the journal and nothing privileged, and can't
#   reach the helper's socket, so no command can climb back to root.
#
# sudo is for wheel only on every host (security.nix), hence a socket rather than sudo rules.
{ config, ... }:
let
  # The hosts tool's key (its private half: secrets/lugh.yaml, pi-hosts-ssh-key).
  hostsKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINqbkqCi5puEgCK6Oq8Hw2sg0UIoGCsB8Fw8IGYLcURt pi-hosts@lugh";
  # It connects over NetBird (CosmosAgentSSH: CosmosInfra to CosmosWatched, TCP 22), so it arrives from lugh's
  # NetBird address.
  lughAddress = config.cosmos.netbird.peers.lugh.ip;
in
{
  flake.modules.nixos.base =
    { lib, pkgs, ... }:
    let
      pi-remote = pkgs.rustPlatform.buildRustPackage {
        pname = "pi-remote";
        version = "0.1.0";
        src = ../features/agent-tools/pi-remote;
        cargoLock.lockFile = ../features/agent-tools/pi-remote/Cargo.lock;
        meta.mainProgram = "pi-remote";
      };
    in
    {
      users.users.pi-diag = {
        isSystemUser = true;
        group = "pi-diag";
        description = "The homelab agent's SSH account (requests to pi-remote-root only)";
        # sshd runs the forced command through the account's shell, so it needs a real one; the command is fixed.
        shell = pkgs.bashInteractive;
        openssh.authorizedKeys.keys = [
          ''restrict,from="${lughAddress}",command="${lib.getExe pi-remote}" ${hostsKey}''
        ];
      };
      users.groups.pi-diag = { };

      users.users.pi-run = {
        isSystemUser = true;
        group = "pi-run";
        extraGroups = [ "systemd-journal" ];
        description = "The homelab agent's checks and approved commands";
      };
      users.groups.pi-run = { };

      systemd.sockets.pi-remote-root = {
        description = "The homelab agent's requests, from pi-diag";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/pi-remote/root.sock" ];
        socketConfig = {
          Accept = true;
          SocketUser = "root";
          SocketGroup = "pi-diag";
          SocketMode = "0660";
          # A request is one short exchange; this many at once means something is looping.
          MaxConnections = 8;
        };
      };
      systemd.services."pi-remote-root@" = {
        description = "The homelab agent's request, checked and carried out";
        serviceConfig = {
          ExecStart = "${lib.getExe pi-remote} --root";
          StandardInput = "socket";
          StandardOutput = "socket";
          StandardError = "journal";
          SyslogIdentifier = "pi-remote";
          # The longest a root command may run (pi-remote's ROOT_TIME), and a margin.
          RuntimeMaxSec = 330;
        };
      };
    };
}
