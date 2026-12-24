# modules/git-hooks.nix
# Checks before each commit, from git-hooks.nix: formatting (the flake's own formatter, so the same as `nix fmt`) and
# dead code (deadnix). Entering the dev shell installs them; on tenjin direnv does that on `cd /Cosmos` (.envrc,
# modules/features/infrastructure/deploy.nix). A misformatted file is formatted in place and the commit stops, to look and add again.
# The same hooks run over the whole repo as `checks.<system>.pre-commit`, which is what CI runs, so the two can't
# disagree. The shell also carries sops, for secrets/. A new worktree needs the dev shell entered once (`nix develop -c
# true`, or direnv) before it can commit.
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
    let
      # The push itself, after the commit has returned. Main takes commits from more than one agent at a time (Claude
      # Code and Antigravity, 2026-12-20), and when another's reached Forgejo first the push was refused, the hook had
      # already said Passed, and the commit sat here unpushed until someone noticed. So when Forgejo's main has moved
      # on, the commits not yet pushed are rebased onto it and pushed again, but only when that can't disturb anything:
      # still on main, nothing half-done, no uncommitted changes. A conflict is undone, leaving things as they were,
      # and the notice says so. Only unpushed commits move (they get new hashes, and are signed again through
      # 1Password, as the push asks it too); nothing already on Forgejo is rewritten.
      pushInBackground = pkgs.writeShellApplication {
        name = "push-to-forgejo";
        runtimeInputs = with pkgs; [
          git
          libnotify
          coreutils
        ];
        text = ''
          tell() { notify-send -a Cosmos "Cosmos repo" "$1" || true; }
          git push -q origin main 2>/dev/null && exit 0

          if ! git fetch -q origin main 2>/dev/null; then
            tell "Push to Forgejo failed (unreachable?); the next commit tries again, or git push."
            exit 0
          fi
          behind=$(git rev-list --count HEAD..origin/main)
          if [ "$behind" -eq 0 ]; then
            tell "Push to Forgejo failed, though main hasn't moved there; try git push to see why."
            exit 0
          fi

          gitdir=$(git rev-parse --git-dir)
          busy=""
          [ "$(git symbolic-ref -q --short HEAD)" = main ] || busy="not on main any more"
          for op in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD; do
            [ -e "$gitdir/$op" ] && busy="a rebase or merge is under way"
          done
          if [ -z "$busy" ] && { ! git diff --quiet || ! git diff --cached --quiet; }; then
            busy="there are uncommitted changes"
          fi
          if [ -n "$busy" ]; then
            tell "Forgejo's main has $behind newer commit(s), so the push was refused; not rebasing, as $busy. When ready: git pull --rebase && git push."
            exit 0
          fi

          if ! git rebase -q origin/main >/dev/null 2>&1; then
            git rebase --abort >/dev/null 2>&1 || true
            tell "Forgejo's main has $behind newer commit(s) that conflict with what's here; nothing changed. Bring them together by hand: git pull --rebase."
            exit 0
          fi
          if git push -q origin main 2>/dev/null; then
            echo "Rebased onto $behind newer commit(s) on Forgejo and pushed."
          else
            tell "Rebased onto Forgejo's newer commits, but the push failed again; try git push."
          fi
        '';
      };
    in
    {
      pre-commit.settings.hooks = {
        treefmt = {
          enable = true;
          package = pkgs.nixfmt-tree;
        };
        deadnix.enable = true;

        # After each commit on main, push it to Forgejo in the background, so the other desktop's sync
        # (modules/desktop/repo-sync.nix) picks it up within minutes. Skipped mid-rebase and in clones of elsewhere;
        # offline, it says so and the next commit pushes both. "Passed" means the push started, not that it landed.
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
                setsid -f ${lib.getExe pushInBackground} >/dev/null 2>&1
              '';
            }
          );
        };
      };

      # sops for editing secrets/*.yaml (.sops.yaml says who can read each); it finds the admin key through 1Password
      # (SOPS_AGE_KEY_CMD, modules/desktop/1password.nix).
      devShells.default = pkgs.mkShellNoCC {
        packages = [
          pkgs.sops
          config.packages.cosmos-remote-tools
        ];
        # The installer points core.hooksPath at a path relative to the checkout it runs in, which means nothing in
        # another worktree, so commits there skipped every hook without a word. An absolute path makes them run in
        # every worktree, or refuse to commit (no .pre-commit-config.yaml) until the dev shell has been entered there.
        shellHook = ''
          ${config.pre-commit.installationScript}
          if ${lib.getExe pkgs.git} rev-parse --git-dir >/dev/null 2>&1; then
            ${lib.getExe pkgs.git} config --local core.hooksPath "$(${lib.getExe pkgs.git} rev-parse --path-format=absolute --git-common-dir)/hooks"
          fi
        '';
      };
    };
}
