# modules/desktop/apps.nix
{ inputs, ... }:
{
  flake.modules.nixos.desktop = {
    home-manager.sharedModules = [
      (
        { pkgs, ... }:
        {
          programs.firefox.enable = true;

          # Helium is the default browser: links via xdg.mimeApps (files.nix), Mod+Shift+B (niri.kdl), and this
          # for terminal tools that read $BROWSER.
          home.sessionVariables.BROWSER = "helium";

          home.packages = with pkgs; [
            # Privacy-focused Chromium (ungoogled-chromium underneath), from its community flake.
            inputs.helium.packages.${pkgs.stdenv.hostPlatform.system}.helium
            discord
            obsidian
            # The agent behind Obsidian's Copilot plugin (its own download is a generic Linux binary): Copilot's
            # OpenCode setting points at this one, with nabu's models as a custom provider.
            opencode
            telegram-desktop
            mpv
            pavucontrol
            # Game streaming from lugh's Wolf (modules/features/wolf.nix), over NetBird.
            moonlight-qt
            # 3D printing: slicing models for the printer.
            orca-slicer
          ];
        }
      )
    ];
  };
}
