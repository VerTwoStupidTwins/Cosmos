# modules/base/packages.nix
# One editor configuration for desktop frames and SSH sessions.
let
  editor =
    pkgs: graphical:
    let
      emacs = if graphical then pkgs.emacs-pgtk else pkgs.emacs-nox;
    in
    (pkgs.emacsPackagesFor emacs).emacsWithPackages (
      epkgs: with epkgs; [
        (pkgs.writeTextDir "share/emacs/site-lisp/default.el" (builtins.readFile ./emacs.el))
        (pkgs.writeTextDir "share/emacs/site-lisp/cosmos-knowledge.el" (
          builtins.readFile ./cosmos-knowledge.el
        ))
        evil
        evil-collection
        magit
        markdown-mode
        nix-mode
        rust-mode
        typescript-mode
        yaml-mode
        qml-mode
        svelte-mode
        vertico
        orderless
        marginalia
        consult
        corfu
        apheleia
      ]
    );
in
{
  flake.modules.nixos.base =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      gui = config.programs.niri.enable;
      emacs = editor pkgs gui;
      # Start a server only on first use. GUI and TTY clients then share buffers on this host.
      client =
        name: flag:
        pkgs.writeShellScriptBin name ''
          export PATH=${emacs}/bin:$PATH
          exec emacsclient --alternate-editor="" ${flag} "$@"
        '';
    in
    {
      environment.systemPackages =
        with pkgs;
        [
          git
          emacs
          (client "emacs-term" "--tty")
          curl
          htop
          lazygit
          ripgrep
          # SSH sessions need kitty's terminal description for full colour and key support.
          kitty.terminfo
        ]
        ++ lib.optional gui (client "emacs-gui" "--create-frame");
      environment.variables = {
        EDITOR = "emacs-term";
        VISUAL = "emacs-term";
      };
    };
  perSystem = { pkgs, ... }: {
    packages.cosmos-emacs = editor pkgs true;
    packages.cosmos-emacs-terminal = editor pkgs false;
    checks.emacs-org = pkgs.runCommand "emacs-org" { } ''
      export HOME="$TMPDIR"
      ${(editor pkgs false)}/bin/emacs --batch -l vertico -l marginalia -l corfu \
        -l default -l ${./org-test.el} -f ert-run-tests-batch-and-exit
      touch "$out"
    '';
    checks.emacs-knowledge = pkgs.runCommand "emacs-knowledge" { } ''
      export HOME="$TMPDIR"
      ${(editor pkgs false)}/bin/emacs --batch -l ${./knowledge-test.el} -f ert-run-tests-batch-and-exit
      touch "$out"
    '';
  };
}
