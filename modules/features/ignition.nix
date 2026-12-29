# modules/features/ignition.nix — Ignition Gateway for local trial projects.
{
  flake.modules.nixos.ignition = {
    virtualisation.oci-containers.containers.ignition = {
      # Pin Inductive Automation's stable Docker Hub release so a reboot cannot upgrade the Gateway.
      image = "docker.io/inductiveautomation/ignition:8.3.11@sha256:f781028da8ca53ae010204b62371a9185450f5e5476a9f4c38f6e40c7b52a1e2";
      # The first visitor creates the administrator. Reach the Gateway through SSH.
      ports = [ "127.0.0.1:8088:8088" ];
      # Keep state in lugh's backup set. Podman assigns it to the image's unprivileged user.
      volumes = [ "/var/lib/ignition:/usr/local/bin/ignition/data:U" ];
    };

    systemd.tmpfiles.rules = [ "d /var/lib/ignition 0700 - - -" ];
    monitor.units = [ "podman-ignition" ];
    monitor.ports.ignition = 8088;
  };
}
