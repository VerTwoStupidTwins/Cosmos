# modules/checks/network.nix
# Keep grants independent of service declarations so a new listener never grants itself access.
{ config, lib, ... }:
let
  inherit (config.cosmos) netbird inventory;
  firewallPorts = fw: {
    inherit (fw)
      allowedTCPPorts
      allowedUDPPorts
      allowedTCPPortRanges
      allowedUDPPortRanges
      ;
  };
  describe =
    _: system:
    let
      c = system.config;
      fw = c.networking.firewall;
      exporters = c.services.prometheus.exporters;
      # Extract only authority and port. Paths and query strings have no bearing on routing.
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
    in
    {
      firewall = {
        inherit (fw) enable allowPing;
        trusted = lib.elem "nb-wt0" fw.trustedInterfaces;
        rules = [
          (firewallPorts fw)
        ]
        ++ lib.optional (fw.interfaces ? nb-wt0) (firewallPorts fw.interfaces.nb-wt0);
      };
      listeners = c.monitor.ports;
      dns =
        if c.services.blocky.enable then
          {
            inherit (c.services.blocky.settings.ports) dns http;
          }
        else
          null;
      sites = lib.mapAttrs upstream (
        lib.filterAttrs (_: site: site.upstream != null) (c.web.sites or { })
      );
      exporters = lib.genAttrs [ "node" "smartctl" "nvidia-gpu" ] (
        name: if exporters.${name}.enable then exporters.${name}.port else null
      );
      scrapes = map (job: {
        name = job.job_name;
        targets = lib.concatMap (s: s.targets or [ ]) job.static_configs;
      }) (lib.filter (job: job.job_name != "probe-http_2xx") c.services.prometheus.scrapeConfigs);
    };
  metadata = {
    hosts = lib.mapAttrs describe config.flake.nixosConfigurations;
    inherit (netbird) peers;
    groups = lib.mapAttrs (_: group: group.members) netbird.groups;
    policies = lib.mapAttrs (_: rule: {
      inherit (rule)
        from
        to
        protocol
        ports
        bidirectional
        ;
    }) netbird.policies;
    media = config.cosmos.media.ports;
    telemetry = { inherit (config.cosmos.observabilityPorts) loki pyroscope tempoOtlp; };
    monitored = lib.mapAttrs (_: host: { inherit (host) monitoring nvidia; }) inventory;
  };
in
{
  perSystem =
    { pkgs, ... }:
    let
      input = pkgs.writeText "network-input.json" (builtins.toJSON metadata);
    in
    {
      packages.network-coverage = pkgs.runCommand "network-coverage.md" { } ''
        ${lib.getExe pkgs.python3} -B ${./network}/audit.py ${input} > "$out"
      '';
      checks.network-coverage = pkgs.runCommand "network-coverage-check" { } ''
        ${lib.getExe pkgs.python3} -B ${./network}/test_audit.py ${input}
        ${lib.getExe pkgs.python3} -B ${./network}/audit.py ${input} --check > "$out"
      '';
    };
}
