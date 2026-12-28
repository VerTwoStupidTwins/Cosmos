# modules/hosts/nabu/klein.nix
# The measured image is in rootless Podman storage. Start it on demand so other tests can use both cards.
{ config, lib, ... }:
let
  lugh = config.cosmos.netbird.peers.lugh.ip;
  key = lib.removeSuffix "\n" (builtins.readFile ../../base/hermes-hosts.pub);
in
{
  hosts.nabu =
    { pkgs, ... }:
    {
      # Keep the API local. This SSH account has no access to the privileged diagnostics socket.
      users.groups.hermes-image = { };
      users.users.hermes-image = {
        isSystemUser = true;
        group = "hermes-image";
        shell = pkgs.bashInteractive;
        openssh.authorizedKeys.keys = [
          ''restrict,from="${lugh}",command="${pkgs.python3}/bin/python3 -I ${./klein/generate.py}" ${key}''
        ];
      };

      virtualisation.podman.enable = true;
      backup.exclude = [ "/home/*/p100-test/models" ];

      systemd.user.services.klein = {
        description = "Klein 9B image generation on both P100s";
        serviceConfig.ExecStart =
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
}
