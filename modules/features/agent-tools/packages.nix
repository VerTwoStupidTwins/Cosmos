# modules/features/agent-tools/packages.nix
# Use the caller's package set so host overlays also apply to the tools it runs.
{ lib, ... }:
let
  agentTools =
    pkgs:
    let
      build =
        name: extra:
        let
          src = ./. + "/${name}";
          manifest = builtins.fromTOML (builtins.readFile (src + "/Cargo.toml"));
        in
        pkgs.rustPlatform.buildRustPackage (
          {
            pname = name;
            inherit (manifest.package) version;
            inherit src;
            cargoLock.lockFile = src + "/Cargo.lock";
            meta.mainProgram = name;
          }
          // extra
        );
    in
    # Keep the retired web server out of CI. Hermes uses its built-in search backend.
    lib.mapAttrs build {
      figures = { };
      hermes-remote = { };
      hosts = { };
      incidents = { };
      # The legacy importer links against the system SQLite under Nix.
      memory.buildInputs = [ pkgs.sqlite ];
      netbird = { };
      notes = { };
      observe = { };
      telegram = { };
    };
in
{
  _module.args.agentTools = agentTools;

  perSystem =
    { pkgs, ... }:
    let
      tools = agentTools pkgs;
    in
    {
      packages = lib.mapAttrs' (name: tool: lib.nameValuePair "agent-${name}" tool) tools;
      checks.agent-tools = pkgs.linkFarm "agent-tools" tools;
    };
}
