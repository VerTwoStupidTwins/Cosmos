# modules/desktop/editors.nix
# Emacs uses the same language tools from the desktop launcher and the shell.
{
  flake.modules.nixos.desktop = {
    home-manager.sharedModules = [
      (
        { lib, pkgs, ... }:
        let
          tools = with pkgs; [
            # Nix and shell; nixfmt matches the repo's treefmt.
            nixd
            nixfmt
            bash-language-server
            shellcheck
            shfmt
            # Rust. rust-analyzer needs cargo and rustc to read a project.
            rust-analyzer
            rustfmt
            clippy
            cargo
            rustc
            # Web and Python.
            nodejs
            typescript
            typescript-language-server
            vtsls
            svelte-language-server
            vscode-langservers-extracted
            prettier
            basedpyright
            ruff
            # QML (the bar), Markdown, TOML, KDL (niri.kdl).
            kdePackages.qtdeclarative
            marksman
            taplo
            kdlfmt
          ];
        in
        {
          # Antigravity's agent CLI (agy, unfree), to try out. nixpkgs builds it for NixOS; `agy update` would
          # download a generic Linux build that doesn't run here, so updates come through nixpkgs.
          home.packages = tools ++ [ pkgs.antigravity-cli ];

          xdg.desktopEntries.emacs = {
            name = "Emacs";
            genericName = "Text Editor";
            exec = "emacs-gui %F";
            icon = "emacs";
            categories = [
              "Development"
              "TextEditor"
            ];
            terminal = false;
          };
          xdg.desktopEntries.cosmos-capture = {
            name = "Capture in Emacs";
            noDisplay = true;
            mimeType = [ "x-scheme-handler/org-protocol" ];
            exec = "emacsclient --alternate-editor=\"\" --no-wait --create-frame -- %u";
          };
          xdg.mimeApps.defaultApplications =
            lib.genAttrs [
              "text/plain"
              "text/markdown"
              "text/org"
              "text/x-nix"
              "text/x-python"
              "text/x-shellscript"
              "text/x-rust"
              "application/json"
              "application/toml"
              "application/yaml"
            ] (_: "emacs.desktop")
            // {
              "x-scheme-handler/org-protocol" = "cosmos-capture.desktop";
            };
        }
      )
    ];
  };
}
