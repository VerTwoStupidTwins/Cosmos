# modules/hosts.nix
# Host names connect the inventory to each machine.
{
  config,
  inputs,
  lib,
  ...
}:
{
  options.hosts = lib.mkOption {
    type = lib.types.lazyAttrsOf lib.types.deferredModule;
    default = { };
  };

  config.flake.nixosConfigurations = lib.mapAttrs (
    name: module:
    inputs.nixpkgs.lib.nixosSystem {
      modules = [
        config.flake.modules.nixos.base
        module
        {
          networking.hostName = name;
          topology.self.hardware.info = config.cosmos.inventory.${name}.description;
        }
      ];
    }
  ) config.hosts;
}
