# modules/hosts/nabu/klein.nix
# The measured image is in rootless Podman storage. Start it on demand so other tests can use both cards.
{
  hosts.nabu =
    { pkgs, ... }:
    {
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
