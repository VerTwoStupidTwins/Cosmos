# modules/documentation.nix
# Generate reports on demand so the directory follows the evaluated host and site declarations.
{ config, lib, ... }:
let
  inherit (config.flake) nixosConfigurations;
  rows = attrs: render: lib.concatStringsSep "\n" (lib.mapAttrsToList render attrs);
  yesNo = enabled: if enabled then "yes" else "no";
  hosts = rows config.cosmos.inventory (
    name: host:
    let
      backups = nixosConfigurations.${name}.config.services.restic.backups;
    in
    "| ${name} | ${host.description} | ${host.monitoring} | ${yesNo host.station} | ${yesNo host.nvidia} | ${yesNo (backups ? nisaba)} |"
  );
  sites = rows config.cosmos.serviceRegistry (
    host: registry:
    rows registry.sites (
      _: site:
      let
        backend =
          (if site.backendHost == null then "unknown" else site.backendHost)
          + lib.optionalString (site.backendPort != null) ":${toString site.backendPort}";
        units = lib.concatStringsSep ", " site.monitoredUnits;
      in
      "| [${site.title}](${site.url}) | ${host} | ${backend} | ${units} | `${site.healthPath}` |"
    )
  );
in
{
  perSystem =
    { pkgs, ... }:
    let
      inventory = pkgs.writeText "host-inventory.md" ''
        # Host inventory

        | Host | Hardware and role | Monitoring | Desktop checks | NVIDIA exporter | Restic to nisaba |
        | --- | --- | --- | --- | --- | --- |
        ${hosts}
      '';
      directory = pkgs.writeText "service-directory.md" ''
        # Web services

        | Site | Proxy host | Backend | Monitored local units | Health path |
        | --- | --- | --- | --- | --- |
        ${lib.concatStringsSep "\n" (lib.filter (s: s != "") (lib.splitString "\n" sites))}
      '';
    in
    {
      packages.host-inventory = inventory;
      packages.service-directory = directory;
      checks.documentation = pkgs.linkFarm "cosmos-docs" {
        "hosts.md" = inventory;
        "services.md" = directory;
      };
    };
}
