# modules/git-hooks.nix
# Checks before each commit, from git-hooks.nix: formatting (the flake's own formatter, so the same as `nix fmt`) and
# dead code (deadnix). Entering the dev shell installs them; on tenjin direnv does that on `cd /Cosmos` (.envrc,
# modules/features/deploy.nix). A misformatted file is formatted in place and the commit stops, to look and add again.
# The same hooks run over the whole repo as `checks.<system>.pre-commit`, which is what CI runs, so the two can't
# disagree. The shell also carries sops, for secrets/.
{ inputs, ... }:
{
  imports = [ inputs.git-hooks.flakeModule ];

  perSystem =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      pre-commit.settings.hooks = {
        treefmt = {
          enable = true;
          package = pkgs.nixfmt-tree;
        };
        deadnix.enable = true;

        # After each commit on main, push it to Forgejo in the background, so the other desktop's sync
        # (modules/desktop/repo-sync.nix) picks it up within minutes. Skipped mid-rebase and in clones of elsewhere;
        # offline, it says so and the next commit pushes both.
        push = {
          enable = true;
          name = "push to Forgejo";
          stages = [ "post-commit" ];
          always_run = true;
          pass_filenames = false;
          entry = lib.getExe (
            pkgs.writeShellApplication {
              name = "push-after-commit";
              runtimeInputs = with pkgs; [
                git
                libnotify
                util-linux
              ];
              text = ''
                [ "$(git symbolic-ref -q --short HEAD)" = main ] || exit 0
                gitdir=$(git rev-parse --git-dir)
                [ -e "$gitdir/rebase-merge" ] || [ -e "$gitdir/rebase-apply" ] && exit 0
                case "$(git remote get-url origin 2>/dev/null)" in
                  *git.gatica.one*) ;;
                  *) exit 0 ;;
                esac
                setsid -f sh -c 'git push -q origin main >/dev/null 2>&1 ||
                  notify-send -a Cosmos "Cosmos repo" "Push to Forgejo failed; the next commit tries again (or git push)."'
              '';
            }
          );
        };
      };

      # sops for editing secrets/*.yaml (.sops.yaml says who can read each); it finds the admin key through 1Password
      # (SOPS_AGE_KEY_CMD, modules/desktop/1password.nix).
      devShells.default = pkgs.mkShellNoCC {
        packages = [ pkgs.sops ];
        shellHook = config.pre-commit.installationScript;
      };
    };
}
