# modules/hosts/nabu/klein.nix
# llama-swap chooses the model. Only the rootless Podman owner has its image and weights.
{
  hosts.nabu =
    {
      pkgs,
      config,
      lib,
      ...
    }:
    let
      owner = config.users.users.twins.name;
      # A new adapter must never pass its health check against the outgoing model.
      ports = {
        klein = 7860;
        realvis = 7861;
        pony = 7862;
        lustify = 7863;
        animagine = 7864;
        bigasp = 7865;
        realistic-vision = 7866;
        zimage = 7867;
        animagine31 = 7868;
        noobai = 7869;
        anima = 7870;
        moss = 7871;
        chroma = 7872;
      };
      launcher = pkgs.writeShellApplication {
        name = "p100-image";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.podman
          pkgs.util-linux
        ];
        text = builtins.readFile ./klein/serve.sh;
      };
      modelConfig =
        model: port:
        let
          unit = if model == "klein" then model else "p100-${model}";
          socket = "/run/klein/${model}.sock";
          cid = "%t/${unit}-podman/container.cid";
        in
        {
          llm.models.${model} = {
            card = "p100";
            preload = false;
            command = "${pkgs.python3.interpreter} -I ${./klein/generate.py} \${PORT} ${socket} ${model} ${toString port}";
          };
          services.llama-swap.settings.models.${model}.ttl = 600;

          # The user manager may run before tmpfiles creates the shared directory.
          systemd.user.paths."${unit}-ready" = {
            unitConfig.ConditionUser = owner;
            wantedBy = [ "default.target" ];
            pathConfig = {
              PathExists = "/run/klein";
              Unit = "${unit}-lease.socket";
            };
          };
          systemd.user.sockets."${unit}-lease" = {
            description = "Hold ${model} while llama-swap has it loaded";
            unitConfig.ConditionUser = owner;
            listenStreams = [ socket ];
            socketConfig = {
              Accept = true;
              SocketMode = "0666";
              RemoveOnStop = true;
            };
          };
          systemd.user.services."${unit}-lease@" = {
            unitConfig.ConditionUser = owner;
            bindsTo = [ "${unit}.service" ];
            after = [ "${unit}.service" ];
            serviceConfig = {
              StandardInput = "socket";
              StandardOutput = "socket";
              ExecStart = pkgs.writeShellScript "image-lease" ''
                echo ready
                exec ${pkgs.coreutils}/bin/cat >/dev/null
              '';
            };
          };
          systemd.user.services.${unit} = {
            description = "P100 image generation with ${model}";
            unitConfig = {
              ConditionUser = owner;
              StopWhenUnneeded = true;
            };
            serviceConfig = {
              # Stop this container before conmon. Killing both left GPU memory allocated.
              RuntimeDirectory = "${unit}-podman";
              RuntimeDirectoryMode = "0700";
              ExecStop = "${pkgs.podman}/bin/podman stop --ignore --time 5 --cidfile ${cid}";
              ExecStopPost = "-${pkgs.podman}/bin/podman rm --force --ignore --time 5 --cidfile ${cid}";
              TimeoutStopSec = 30;
              KillMode = "mixed";
              # sd.cpp can echo prompts to the journal.
              StandardOutput = "null";
              StandardError = "null";
              ExecStart = "${lib.getExe launcher} ${model} ${toString port}";
            };
          };
        };
    in
    lib.mkMerge (
      [
        {
          virtualisation.podman.enable = true;
          backup.exclude = [ "/home/*/p100-test/models" ];
          # Directory permissions gate the sockets without exposing the user's systemd bus.
          users.users.twins.linger = true;
          users.groups.klein-clients = { };
          systemd.services.llama-swap.serviceConfig.SupplementaryGroups = [ "klein-clients" ];
          systemd.tmpfiles.rules = [ "d /run/klein 0710 ${owner} klein-clients -" ];
        }
      ]
      ++ lib.mapAttrsToList modelConfig ports
    );
}
