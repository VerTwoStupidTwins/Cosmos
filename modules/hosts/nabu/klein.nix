# modules/hosts/nabu/klein.nix
# llama-swap manages residency, but only the rootless Podman owner has the pinned image and weights.
{
  hosts.nabu =
    { pkgs, config, ... }:
    let
      owner = config.users.users.twins.name;
      socket = "/run/klein/lease";
    in
    {
      virtualisation.podman.enable = true;
      backup.exclude = [ "/home/*/p100-test/models" ];

      llm.models.klein = {
        card = "p100";
        preload = false;
        command = "${pkgs.python3.interpreter} -I ${./klein/generate.py} \${PORT} ${socket}";
      };
      # Keep both cards warm for follow-up prompts, then release them together.
      services.llama-swap.settings.models.klein.ttl = 600;

      # A connection pins the user service for exactly the lifetime of the adapter.
      # The parent directory gates access without exposing the user's systemd bus.
      users.users.twins.linger = true;
      users.groups.klein-clients = { };
      systemd.services.llama-swap.serviceConfig.SupplementaryGroups = [ "klein-clients" ];
      systemd.tmpfiles.rules = [ "d /run/klein 0710 ${owner} klein-clients -" ];
      # During a switch the lingering user manager can run before tmpfiles creates /run/klein.
      systemd.user.paths.klein-ready = {
        unitConfig.ConditionUser = owner;
        wantedBy = [ "default.target" ];
        pathConfig = {
          PathExists = "/run/klein";
          Unit = "klein-lease.socket";
        };
      };
      systemd.user.sockets.klein-lease = {
        description = "Hold Klein while llama-swap has the P100 group loaded";
        unitConfig.ConditionUser = owner;
        listenStreams = [ socket ];
        socketConfig = {
          Accept = true;
          SocketMode = "0666";
          RemoveOnStop = true;
        };
      };
      systemd.user.services."klein-lease@" = {
        unitConfig.ConditionUser = owner;
        bindsTo = [ "klein.service" ];
        after = [ "klein.service" ];
        serviceConfig = {
          StandardInput = "socket";
          StandardOutput = "socket";
          ExecStart = pkgs.writeShellScript "klein-lease" ''
            echo ready
            exec ${pkgs.coreutils}/bin/cat >/dev/null
          '';
        };
      };
      systemd.user.services.klein = {
        description = "Klein 9B image generation on both P100s";
        unitConfig = {
          ConditionUser = owner;
          StopWhenUnneeded = true;
        };
        serviceConfig = {
          # sd.cpp can echo prompts to the journal.
          StandardOutput = "null";
          StandardError = "null";
          ExecStart =
            pkgs.writeShellApplication {
              name = "klein";
              runtimeInputs = [
                pkgs.coreutils
                pkgs.podman
              ];
              text = builtins.readFile ./klein/serve.sh;
            }
            + "/bin/klein";
        };
      };
    };
}
