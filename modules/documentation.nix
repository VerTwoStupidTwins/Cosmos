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
  sites = rows nixosConfigurations (
    host: system:
    rows (system.config.web.sites or { }) (
      name: site:
      let
        title = if site.homepage == null then name else site.homepage.name;
      in
      "| [${title}](https://${name}.gatica.one) | ${host} | `${site.healthPath}` |"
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

        | Site | Proxy host | Health path |
        | --- | --- | --- |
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
