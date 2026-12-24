# modules/features/infrastructure/remote-dev.nix
# Keep evaluation off the laptops even when the worktree has changes that only exist locally.
{ lib, withSystem, ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      client = pkgs.writeShellApplication {
        name = "cosmos-remote";
        runtimeInputs = with pkgs; [
          coreutils
          git
          gnutar
          jq
          openssh
          zstd
        ];
        # Use the machine's Nix client so its daemon and flake support match.
        text = ''
          workerDir=${./remote-dev}
        ''
        + builtins.readFile ./remote-dev/client.sh;
      };
      tools = pkgs.runCommand "cosmos-remote-tools" { } ''
        mkdir -p "$out/bin"
        for name in check build test diff; do
          ln -s ${lib.getExe client} "$out/bin/cosmos-$name"
        done
      '';
    in
    {
      packages.cosmos-remote-tools = tools;
      checks.cosmos-remote-tools = pkgs.runCommand "cosmos-remote-check" { } ''
        ${lib.getExe pkgs.shellcheck} -s bash ${./remote-dev/worker.sh}
        for cmd in ${tools}/bin/*; do "$cmd" --help; done
        touch "$out"
      '';
    };
  flake.modules.nixos.deploy = { pkgs, ... }: {
    environment.systemPackages = [
      (withSystem pkgs.stdenv.hostPlatform.system ({ config, ... }: config.packages.cosmos-remote-tools))
    ];
  };
}
