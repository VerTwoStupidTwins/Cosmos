# modules/inventory.nix
# The collector needs to discover targets without evaluating each target's NixOS configuration.
{ lib, ... }:
{
  options.cosmos.inventory = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          description = lib.mkOption { type = lib.types.str; };
          monitoring = lib.mkOption {
            type = lib.types.enum [
              "always"
              "intermittent"
              "off"
            ];
            description = "Only always-on hosts receive ping probes and downtime alerts.";
          };
          nvidia = lib.mkEnableOption "scraping the NVIDIA exporter";
          station = lib.mkEnableOption "desktop health checks";
        };
      }
    );
  };
}
