# modules/desktop/repo-sync.nix
#
# Keeps /Cosmos on each desktop in step with Forgejo, the hub (modules/features/infrastructure/forgejo.nix). Every commit on main is
# pushed straight away by a Git hook (modules/git-hooks.nix); this timer fetches every five minutes and at login, and
# fast-forwards main when that's all it takes. It never merges and never touches work in progress: on another branch,
# mid-rebase, or with uncommitted changes it leaves things be, and says once when main is behind or has diverged.
#
# It fetches over HTTPS with a token that can only read repositories (forgejo-read-token, the same as CI's), as SSH
# would mean a 1Password prompt every five minutes. Pushing stays on SSH, from the commit itself.
{
  flake.modules.nixos.desktop =
    { config, pkgs, ... }:
    let
      repo = "/Cosmos";
      tokenFile = config.sops.secrets.forgejo-read-token.path;

      sync = pkgs.writeShellApplication {
        name = "cosmos-sync";
        runtimeInputs = with pkgs; [
          git
          libnotify
          coreutils
        ];
        text = ''
          cd ${repo}
          state=''${XDG_STATE_HOME:-$HOME/.local/state}/cosmos-sync
          mkdir -p "$(dirname "$state")"

          # Says something once per state of Forgejo's main, not every five minutes.
          tell() {
            key="$(git rev-parse origin/main) $1"
            [ "$(cat "$state" 2>/dev/null)" = "$key" ] && return
            notify-send -a Cosmos "Cosmos repo" "$2"
            echo "$key" > "$state"
          }

          # The token goes in through the environment, not the command line, where any process could read it.
          GIT_CONFIG_COUNT=2 \
          GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=''' \
          GIT_CONFIG_KEY_1=http.extraHeader GIT_CONFIG_VALUE_1="Authorization: token $(cat ${tokenFile})" \
            git fetch -q https://git.gatica.one/twins/Cosmos.git +refs/heads/main:refs/remotes/origin/main \
            || { echo "Forgejo unreachable; trying again later"; exit 0; }

          [ "$(git symbolic-ref -q --short HEAD)" = main ] || exit 0
          gitdir=$(git rev-parse --git-dir)
          for busy in rebase-merge rebase-apply MERGE_HEAD CHERRY_PICK_HEAD; do
            [ -e "$gitdir/$busy" ] && exit 0
          done

          behind=$(git rev-list --count HEAD..origin/main)
          ahead=$(git rev-list --count origin/main..HEAD)
          [ "$behind" -eq 0 ] && exit 0

          if [ "$ahead" -gt 0 ]; then
            tell diverged "main has commits here and on Forgejo: git pull --rebase to bring them together."
          elif ! git diff --quiet || ! git diff --cached --quiet; then
            tell dirty "$behind new commit(s) on Forgejo, not pulled while there are uncommitted changes here."
          else
            git merge -q --ff-only origin/main
            echo "Pulled $behind commit(s), now at $(git log -1 --format='%h %s')"
          fi
        '';
      };
    in
    {
      sops.secrets.forgejo-read-token = {
        sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        owner = "twins";
      };

      # The checkout sits at the root, where only root can make a folder: made here, owned by the owner, so a new
      # desktop only needs the clone (`git clone https://git.gatica.one/twins/Cosmos.git /Cosmos`). Until then the
      # timer runs and the service skips itself (ConditionPathExists).
      systemd.tmpfiles.settings.cosmos-repo.${repo}.d = {
        user = "twins";
        group = "users";
        mode = "0755";
      };

      home-manager.users.twins = {
        systemd.user.services.cosmos-sync = {
          Unit = {
            Description = "Fast-forward /Cosmos from Forgejo";
            ConditionPathExists = "${repo}/.git";
          };
          Service = {
            Type = "oneshot";
            ExecStart = "${sync}/bin/cosmos-sync";
          };
        };

        systemd.user.timers.cosmos-sync = {
          Unit.Description = "Fast-forward /Cosmos from Forgejo every five minutes";
          Timer = {
            OnStartupSec = "1min";
            OnUnitActiveSec = "5min";
          };
          Install.WantedBy = [ "timers.target" ];
        };
      };
    };
}
