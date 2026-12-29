# modules/features/ignition-designer.nix — Ignition Designer Launcher for Niri desktops.
{
  flake.modules.nixos.ignition-designer =
    { pkgs, ... }:
    let
      launcher = pkgs.stdenvNoCC.mkDerivation {
        pname = "ignition-designer-launcher";
        version = "1.3.11";
        # Inductive Automation distributes this launcher with Ignition 8.3.11.
        src = pkgs.fetchurl {
          url = "https://releases.inductiveautomation.com/launchers/8.3.11/designerlauncher.tar.gz";
          hash = "sha256-xfeglma7xZUYwjoRCFpRgAlStQ3vxrVjtoiezxIM/bc=";
        };
        dontFixup = true;
        installPhase = ''
          mkdir -p "$out"
          cp -r app runtime designerlauncher.sh "$out/"
          # Keep Java in the foreground so steam-run stays alive and errors reach the terminal.
          substituteInPlace "$out/designerlauncher.sh" --replace-fail '>/dev/null 2>&1 &' ' '
          test -x "$out/runtime/bin/java"
          test -f "$out/app/launcher.png"
        '';
      };
      # JavaFX needs GTK and the X11 video mode extension even under XWayland.
      steamRun =
        (pkgs.steam.override {
          extraPkgs = p: [
            p.gtk3
            p.libxxf86vm
          ];
        }).run;
      designer = pkgs.writeShellApplication {
        name = "ignition-designer";
        text = ''
          exec ${steamRun}/bin/steam-run bash ${launcher}/designerlauncher.sh "$@"
        '';
      };
      shortcut = pkgs.makeDesktopItem {
        name = "ignition-designer";
        desktopName = "Ignition Designer Launcher";
        exec = "${designer}/bin/ignition-designer";
        icon = "${launcher}/app/launcher.png";
        categories = [ "Development" ];
      };
    in
    {
      environment.systemPackages = [
        designer
        shortcut
      ];
    };
}
