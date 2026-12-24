# modules/features/hermes/forgejo.nix
# The clone and the Forgejo MCP server authenticate as the same agent account.

{
  flake.modules.nixos.hermes =
    {
      config,
      lib,
      pkgs,
      hermesPaths,
      ...
    }:
    let
      inherit (hermesPaths) cosmosClone forgejoTokenDir;
      # Hermes' own account on Forgejo (forgejo.nix, on this host too), so the pull requests it opens are its own and
      # main's protection can keep it off main. Only Pocket ID signs in to Forgejo's web pages, so the account never
      # signs in there; it works through its token, which forgejo-hermes-account makes once and keeps here, readable by
      # Forgejo and Hermes only. To replace it: delete the token in Forgejo and the file here, then restart that unit.
      forgejo = config.services.forgejo;
      forgejoAccount = "hermes";
      forgejoToken = "${forgejoTokenDir}/token";
      # Git asks this for the clone's credentials: Hermes' Forgejo account and its token.
      forgejoCredentials = pkgs.writeShellScript "forgejo-credentials" ''
        [ "$1" = get ] || exit 0
        echo username=${forgejoAccount}
        echo "password=$(cat ${forgejoToken})"
      '';
    in
    {
      systemd.services = {
        # The code profile's clone of Cosmos (cosmosClone), over HTTPS as Hermes' Forgejo account, committing as
        # Hermes, unsigned (main doesn't require signatures; Hermes never pushes to it). Made once, then left to
        # Hermes; the dev shell installs the Git hooks. It retries until the account is a collaborator on the repo.
        hermes-cosmos-clone = {
          description = "Hermes' clone of the Cosmos repo";
          after = [
            "forgejo-hermes-account.service"
            "network-online.target"
          ];
          wants = [
            "forgejo-hermes-account.service"
            "network-online.target"
          ];
          wantedBy = [ "multi-user.target" ];
          startLimitIntervalSec = 0;
          path = [
            pkgs.git
            config.nix.package
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            Restart = "on-failure";
            RestartSec = 60;
            User = "hermes";
            Group = "hermes";
          };
          script = ''
            set -euo pipefail
            if [ ! -d ${cosmosClone}/.git ]; then
              git -c credential.helper=${forgejoCredentials} clone https://git.gatica.one/twins/Cosmos.git ${cosmosClone}
            fi
            cd ${cosmosClone}
            git config credential.helper ${forgejoCredentials}
            git config user.name Hermes
            git config user.email ${forgejoAccount}@git.gatica.one
            git config commit.gpgsign false
            git config tag.gpgsign false
            nix develop --command true || echo "The dev shell didn't load, so the Git hooks aren't installed" >&2
          '';
        };

        # Hermes' Forgejo account and its token (forgejoToken), made with Forgejo's own admin commands once Forgejo has
        # started, the way forgejo-setup makes the sign-in source. Each is made only when it's missing. The token may
        # push and open pull requests on repos the account collaborates on (the owner adds it to Cosmos with Write),
        # and main's branch protection keeps it to other branches.
        forgejo-hermes-account = {
          description = "Hermes' account and token on Forgejo";
          after = [ "forgejo.service" ];
          requires = [ "forgejo.service" ];
          wantedBy = [ "forgejo.service" ];
          partOf = [ "forgejo.service" ];
          startLimitIntervalSec = 0;
          environment = {
            inherit (config.systemd.services.forgejo.environment)
              USER
              HOME
              FORGEJO_WORK_DIR
              FORGEJO_CUSTOM
              ;
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            Restart = "on-failure";
            RestartSec = 15;
            User = forgejo.user;
            Group = forgejo.group;
            WorkingDirectory = forgejo.stateDir;
            UMask = "0027";
          };
          script =
            let
              exe = lib.getExe forgejo.package;
            in
            ''
              set -euo pipefail
              if ! ${exe} admin user list | ${lib.getExe pkgs.gawk} '$2 == "${forgejoAccount}" { found = 1 } END { exit !found }'; then
                ${exe} admin user create --username ${forgejoAccount} --fullname Hermes \
                  --email ${forgejoAccount}@git.gatica.one --random-password --must-change-password=false
              fi
              if [ ! -s ${forgejoToken} ]; then
                ${exe} admin user generate-access-token --username ${forgejoAccount} \
                  --token-name "hermes-$(date +%F)" --scopes write:repository,write:issue,read:user --raw \
                  > ${forgejoToken}.new
                mv ${forgejoToken}.new ${forgejoToken}
              fi
            '';
        };
      };
      services.hermes-agent = {
        mcpServers.forgejo.command = toString (
          pkgs.writeShellScript "forgejo-mcp" ''
            FORGEJO_ACCESS_TOKEN=$(cat ${forgejoToken}) \
              FORGEJO_URL=https://git.gatica.one exec ${lib.getExe pkgs.forgejo-mcp}
          ''
        );
      };
    };

}
