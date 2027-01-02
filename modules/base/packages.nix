# modules/base/packages.nix
# One editor configuration for desktop frames and SSH sessions.
{ inputs, ... }:
let
  editor =
    pkgs: graphical:
    let
      overlay = pkgs.extend inputs.emacs-overlay.overlays.default;
      emacs = if graphical then pkgs.emacs-pgtk else pkgs.emacs-nox;
      # Upstream Md-roam is outside the ELPA and MELPA package sets.
      mdRoam = pkgs.fetchFromGitHub {
        owner = "nobiot";
        repo = "md-roam";
        rev = "1113a568138c1e1084a3cd41a04a9cff2ff14a72";
        hash = "sha256-YxkL6vqabh2qkmgH2zUNFhUoQBQ07sjj9bFdFrWGlf0=";
      };
      # Upstream org-timeblock still imports compat-macs for pre-29 Org
      # (issue 65). Use the native folding API on our Emacs 31 builds.
      timeblock = pkgs.fetchFromGitHub {
        owner = "ichernyshovvv";
        repo = "org-timeblock";
        rev = "e61e5734b49f933ed178029f804a0499f3308e1e";
        hash = "sha256-NOc45zpfvia61YpLiggP/YgJeLttNAd/Cdeh1CfxGdw=";
      };
    in
    overlay.emacsWithPackagesFromUsePackage {
      package = emacs;
      config = ./emacs/packages.el;
      alwaysEnsure = true;
      extraEmacsPackages = _: [
        (pkgs.writeTextDir "share/emacs/site-lisp/default.el" (
          pkgs.lib.concatMapStringsSep "\n" builtins.readFile [
            ./emacs.el
            ./emacs/packages.el
            ./emacs/org.el
            ./emacs/roam.el
            ./emacs/campaign.el
            ./emacs/campaign-starters.el
            ./emacs/research.el
            ./emacs/appearance.el
            ./emacs/editor.el
            ./emacs/development.el
            ./emacs/dashboard.el
          ]
          + ''
            (setq nov-unzip-program "${pkgs.unzip}/bin/unzip")
          ''
        ))
        (pkgs.writeTextDir "share/emacs/site-lisp/cosmos-knowledge.el" (
          builtins.readFile ./cosmos-knowledge.el
        ))
        (pkgs.runCommand "md-roam" { } ''
          install -Dm644 ${mdRoam}/md-roam.el "$out/share/emacs/site-lisp/md-roam.el"
        '')
        (pkgs.runCommand "org-timeblock" { } ''
          mkdir -p "$out/share/emacs/site-lisp"
          sed -e '/^(require .compat/d' -e '/^(compat-version/,/^(defun org-timeblock-show-context/{ /^(defun org-timeblock-show-context/!d; }' \
              -e 's/(compat-call org-fold-show-context/(org-fold-show-context/' \
              ${timeblock}/org-timeblock.el > "$out/share/emacs/site-lisp/org-timeblock.el"
        '')
      ];
    };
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
    checks.emacs-editor = pkgs.runCommand "emacs-editor" { } ''
      export HOME="$TMPDIR"
      ${(editor pkgs false)}/bin/emacs --batch -l vertico -l marginalia -l corfu \
        -l default -l ${./editor-test.el} -f ert-run-tests-batch-and-exit
      touch "$out"
    '';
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
