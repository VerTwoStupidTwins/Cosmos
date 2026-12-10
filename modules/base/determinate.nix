# modules/base/determinate.nix
# Determinate Nix on every host: Determinate's validated Nix build and its daemon, determinate-nixd, in place of the
# nixpkgs nix-daemon. Same Nix base (2.35.6), so no store-schema change and rollback is safe.
{ inputs, ... }:
{
  flake.modules.nixos.base = {
    imports = [ inputs.determinate.nixosModules.default ];

    # Keeps nixpkgs#… and <nixpkgs> on the system's nixpkgs; the module would otherwise point them at nixpkgs-weekly.
    nix.registry.nixpkgs.flake = inputs.nixpkgs;

    # nh clean already collects garbage on a schedule; Determinate's disk-driven GC on top would be a second policy.
    # Crash reports go to Determinate's Sentry by default.
    environment.etc."determinate/config.json".text = builtins.toJSON {
      garbageCollector.strategy = "disabled";
      telemetry.sentry.endpoint = null;
    };
  };

  # The builder fetches Determinate Nix from its own cache instead of building it from source; Attic passes it on to
  # every other host through cache-pull.
  flake.modules.nixos.builder.nix.settings = {
    extra-substituters = [ "https://install.determinate.systems" ];
    extra-trusted-public-keys = [ "cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM=" ];
  };
}
