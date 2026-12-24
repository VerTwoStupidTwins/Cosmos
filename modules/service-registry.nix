# modules/service-registry.nix
# Project host declarations once. A registry entry never grants network access or selects backup paths.
{ config, lib, ... }:
let
  inherit (config.cosmos) serviceRegistry;
  inherit (config.flake) nixosConfigurations;
  # Extract just the upstream authority and port. Widget settings and upstream paths can carry credentials.
  upstream =
    _: site:
    let
      m = builtins.match "(https?)://([a-zA-Z0-9.-]+)(:([0-9]+))?(/.*)?" site.upstream;
    in
    if m == null then
      null
    else
      {
        scheme = builtins.elemAt m 0;
        host = builtins.elemAt m 1;
        port = builtins.elemAt m 3;
      };
  peerNames = lib.mapAttrs' (name: peer: lib.nameValuePair peer.ip name) config.cosmos.netbird.peers;
  describe =
    host: system:
    let
      c = system.config;
      sites = c.web.sites or { };
      upstreams = lib.mapAttrs upstream (lib.filterAttrs (_: site: site.upstream != null) sites);
      job = c.services.restic.backups.nisaba or null;
      units = lib.mapAttrs (_: unit: {
        inherit (unit)
          enable
          requires
          after
          before
          wants
          bindsTo
          ;
        paths = unit.unitConfig.RequiresMountsFor or [ ];
      }) c.systemd.services;
      state =
        lib.mapAttrs
          (_: unit: {
            state = unit.serviceConfig.StateDirectory;
            dynamic = unit.serviceConfig.DynamicUser or false;
          })
          (lib.filterAttrs (_: unit: unit.enable && unit.serviceConfig ? StateDirectory) c.systemd.services);
    in
    {
      inherit units state upstreams;
      listeners = c.monitor.ports;
      monitored = c.monitor.units;
      backupScheduled = job != null && (job.timerConfig.OnCalendar or null) != null;
      sites = lib.mapAttrs (
        name: site:
        let
          target = upstreams.${name} or null;
          backend =
            if site.upstream == null then
              host
            else if target == null then
              null
            else
              peerNames.${target.host} or (lib.removeSuffix ".netbird.cloud" target.host);
        in
        {
          inherit (site)
            url
            healthUrl
            healthPath
            shared
            sso
            monitoredUnits
            listener
            ;
          title = if site.homepage == null then name else site.homepage.name;
          category = if site.homepage == null then null else site.homepage.group;
          backendHost = backend;
          backendPort =
            if target == null then
              site.port
            else if target.port != null then
              lib.toInt target.port
            else if target.scheme == "https" then
              443
            else
              80;
          kind =
            if site.selfServed then
              "self-served"
            else if site.upstream != null then
              "upstream"
            else
              "local";
        }
      ) sites;
    };
  # Limit the exported unit data to monitored services. In particular, omit command lines and state paths.
  discover = _: host: {
    inherit (host) sites listeners backupScheduled;
    units = lib.genAttrs host.monitored (
      name:
      let
        unit = host.units.${name} or null;
      in
      if unit == null then
        null
      else
        {
          inherit (unit)
            enable
            requires
            wants
            after
            ;
          hasStateDirectory = host.state ? ${name};
        }
    );
  };
in
{
  options.cosmos.serviceRegistry = lib.mkOption {
    type = lib.types.lazyAttrsOf lib.types.raw;
    readOnly = true;
    default = lib.mapAttrs describe nixosConfigurations;
    description = "Evaluated service metadata by host for checks and discovery.";
  };
  config.perSystem =
    { pkgs, ... }:
    let
      registry = pkgs.writeText "service-registry.json" (
        builtins.toJSON {
          version = 1;
          hosts = lib.mapAttrs discover serviceRegistry;
        }
      );
    in
    {
      packages.service-registry = registry;
      checks.service-registry = pkgs.runCommand "service-registry-check" { } ''
        ${lib.getExe pkgs.python3} -B ${./checks/registry}/test_registry.py ${registry}
        cp ${registry} "$out"
      '';
    };
}
