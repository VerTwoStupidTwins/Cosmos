# modules/features/ignition.nix — Ignition Gateway for local trial projects.
{
  flake.modules.nixos.ignition = { config, pkgs, ... }: {
    virtualisation.oci-containers.containers.ignition = {
      # Pin Inductive Automation's stable Docker Hub release so a reboot cannot upgrade the Gateway.
      image = "docker.io/inductiveautomation/ignition:8.3.11@sha256:f781028da8ca53ae010204b62371a9185450f5e5476a9f4c38f6e40c7b52a1e2";
      dependsOn = [ "ignition-db" ];
      extraOptions = [ "--network=container:ignition-db" ];
      # Keep state in lugh's backup set. Podman assigns it to the image's unprivileged user.
      volumes = [ "/var/lib/ignition:/usr/local/bin/ignition/data:U" ];
    };

    virtualisation.oci-containers.containers.ignition-db = {
      # Docker Hub's official PostgreSQL 17 image. Major upgrades require a dump and restore.
      image = "docker.io/library/postgres:17-bookworm@sha256:b05ed042e6779f57c6a9b67eb475035c254a7ac8b6dfb1280491aa5bd83da3b8";
      # Only the Gateway joins this network namespace. Only nginx needs the UI on lugh’s loopback.
      ports = [ "127.0.0.1:8088:8088" ];
      # Peer authentication handles maintenance. Discard the random bootstrap password.
      entrypoint = "/bin/bash";
      cmd = [
        "-ec"
        ''
          export POSTGRES_PASSWORD="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
          exec docker-entrypoint.sh postgres -c listen_addresses=127.0.0.1
        ''
      ];
      environment = {
        PGDATA = "/var/lib/postgresql/cluster";
        POSTGRES_HOST_AUTH_METHOD = "reject";
        POSTGRES_INITDB_ARGS = "--auth-local=peer --auth-host=scram-sha-256";
      };
      volumes = [
        "/var/lib/ignition-db:/var/lib/postgresql"
        "${./ignition/init.sh}:/docker-entrypoint-initdb.d/ignition.sh:ro"
      ];
    };

    # A replacement database container creates a new network namespace.
    systemd.services.podman-ignition.partOf = [ "podman-ignition-db.service" ];
    systemd.services.podman-ignition-db.upholds = [ "podman-ignition.service" ];
    # Bind mounts hide the image defaults. Seed through a second mount so an interrupted
    # first boot can resume without overwriting settings or projects.
    systemd.services.podman-ignition.preStart = ''
      if [ ! -f /var/lib/ignition/.seeded ]; then
        ${pkgs.podman}/bin/podman run --rm --network=none --image-volume=ignore \
          --volume /var/lib/ignition:/seed:U --entrypoint /bin/sh \
          ${config.virtualisation.oci-containers.containers.ignition.image} -ec '
            cp -R --update=none /usr/local/bin/ignition/data/. /seed/
            test -s /seed/gateway.xml_clean
            touch /seed/.seeded
          '
      fi
    '';

    systemd.tmpfiles.rules = [
      "d /var/lib/ignition 0700 - - -"
      "d /var/lib/ignition-db 0700 999 999 -"
    ];
    web.sites.ignition = {
      port = 8088;
      listener = "ignition";
      monitoredUnits = [ "podman-ignition" ];
      # Perspective sessions use WebSockets through the same private HTTPS endpoint.
      websockets = true;
    };
    monitor.units = [ "podman-ignition-db" ];

    # A copy of live PostgreSQL files would be inconsistent.
    backup.exclude = [ "/var/lib/ignition-db/cluster" ];
    services.restic.backups.nisaba.backupPrepareCommand = ''
      umask 077
      ${pkgs.podman}/bin/podman exec -u postgres ignition-db pg_dump -Fc ignition > /var/lib/ignition-db/ignition.tmp
      mv /var/lib/ignition-db/ignition.tmp /var/lib/ignition-db/ignition.dump
    '';
  };
}
