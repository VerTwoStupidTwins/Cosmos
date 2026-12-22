# modules/checks/inventory.nix
# Network grants are reviewed separately from monitoring targets. Catch missing and stale grants in CI.
{ config, lib, ... }:
let
  inherit (config.cosmos) inventory netbird;
  watched = lib.attrNames (lib.filterAttrs (_: host: host.monitoring != "off") inventory);
  members = lib.sort builtins.lessThan netbird.groups.CosmosWatched.members;
  problems =
    lib.optional (
      lib.attrNames config.hosts != lib.attrNames inventory
    ) "Inventory names must match hosts"
    ++
      lib.optional (members != watched)
        "CosmosWatched has ${lib.concatStringsSep ", " members}, expected ${lib.concatStringsSep ", " watched}"
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: host:
        lib.optional (!(builtins.hasAttr name netbird.peers)) "${name} needs a NetBird peer"
        ++ lib.optional (
          host.station && !(builtins.hasAttr name config.cosmos.hostKeys)
        ) "${name} needs a station SSH host key"
      ) inventory
    );
in
{
  perSystem = { pkgs, ... }: {
    checks.inventory =
      if problems == [ ] then
        pkgs.writeText "inventory-check" "ok"
      else
        throw (lib.concatStringsSep "\n" problems);
  };

  flake.modules.nixos.base =
    { config, ... }:
    let
      name = config.networking.hostName;
      host = inventory.${name};
    in
    {
      assertions = [
        {
          assertion = (host.monitoring != "off") == (config ? observed);
          message = "${name} must agree with its inventory entry about importing nixos.observed";
        }
        {
          assertion = host.nvidia == (config.observed.nvidia or false);
          message = "${name} NVIDIA exporter and scrape settings disagree";
        }
        {
          assertion = host.station == config.monitor.allowStation;
          message = "${name} desktop monitoring and station access disagree";
        }
      ];
    };
}
