{
  flake.modules.nixos.desktop = {
    programs._1password.enable = true;

    programs._1password-gui = {
      enable = true;
      polkitPolicyOwners = [ "twins" ];
    };

    home-manager.sharedModules = [
      {
        home.sessionVariables = {
          SSH_AUTH_SOCK = "$HOME/.1password/agent.sock";
          SOPS_AGE_KEY_CMD = "op read op://wjyh7zy4j3dddmx5xw6sk3thpi/sops-admin-age/private_key";
        };

        home.file.".ssh/github.pub".text =
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMXU4Nx8Z3Vst+FwsXIlz6bjJLtvU4ZwMUd9Rw/5mZbc";

        xdg.configFile."1Password/ssh/agent.toml".text = ''
          	  [[ssh-keys]]
                    vault = "Cosmos Runtime"
                    [[ssh-keys]]
                    vault = "Private"
        '';

        programs.git.signing = {
          format = "ssh";
          key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMXU4Nx8Z3Vst+FwsXIlz6bjJLtvU4ZwMUd9Rw/5mZbc";
          signByDefault = true;
        };

        programs.ssh = {
          enable = true;
          enableDefaultConfig = false;
          # The Git key, for GitHub and the homelab's Forgejo (modules/features/infrastructure/forgejo.nix) alike.
          settings."github.com git.gatica.one" = {
            IdentityFile = "~/.ssh/github.pub";
            IdentitiesOnly = true;
          };
        };
      }
      (
        { config, ... }:
        {
          home.file.".ssh/allowed_signers".text =
            "${config.programs.git.settings.user.email} ${config.programs.git.signing.key}\n";

          programs.git.settings.gpg.ssh.allowedSignersFile = "~/.ssh/allowed_signers";
        }
      )
    ];
  };
}
