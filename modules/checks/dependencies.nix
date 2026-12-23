# modules/checks/dependencies.nix
# Only dependency metadata belongs in the report. Commands and environment files may contain credentials.
{ config, lib, ... }:
let
  describe =
    _: system:
    let
      c = system.config;
      oci = c.virtualisation.oci-containers;
    in
    {
      postgresTarget = c.systemd.targets.postgresql.enable or false;
      mounts = lib.mapAttrs (_: fs: lib.elem "nofail" fs.options) c.fileSystems;
      services = lib.mapAttrs (_: unit: {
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
      containers = lib.mapAttrs' (
        name: container:
        lib.nameValuePair (container.serviceName or "${oci.backend}-${name}") (
          lib.filter (path: lib.hasPrefix "/" path && !(lib.hasPrefix "/nix/store/" path)) (
            map (volume: lib.head (lib.splitString ":" volume)) container.volumes
          )
        )
      ) oci.containers;
    };
  metadata = lib.mapAttrs describe config.flake.nixosConfigurations;
in
{
  perSystem =
    { pkgs, ... }:
    let
      input = pkgs.writeText "dependency-input.json" (builtins.toJSON metadata);
      run = "${lib.getExe pkgs.python3} -B ${./dependencies}/audit.py ${input}";
    in
    {
      packages.service-dependencies = pkgs.runCommand "service-dependencies.md" { } ''
        ${run} > "$out"
      '';
      checks.service-dependencies = pkgs.runCommand "service-dependencies-check" { } ''
        ${lib.getExe pkgs.python3} -B ${./dependencies}/test_audit.py
        ${run} --check > "$out"
      '';
    };
}
