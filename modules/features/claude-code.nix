{ inputs, ... }:
{
  # Claude Code on the desktops, with MCP servers for the homelab: NixOS options and packages (mcp-nixos), Grafana's
  # metrics, logs and dashboards, read-only (a Viewer service account, mcp-desktops), the repos and CI on
  # git.gatica.one (the read token repo sync uses), and current library docs (context7, Upstash's service: what's
  # looked up leaves the house). Language servers for Rust and Nix, so it sees what the compiler sees.
  #
  # The servers are in ~/.config/mcp/mcp.json (programs.mcp), which other MCP clients can read too; secrets are read
  # from sops files when a server starts, never written into the store.
  flake.modules.nixos.claude-code =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      nixpkgs.overlays = [ inputs.claude-code.overlays.default ];

      nix.settings = {
        substituters = [ "https://claude-code.cachix.org" ];
        trusted-public-keys = [ "claude-code.cachix.org-1:YeXf2aNu7UTX8Vwrze0za1WEDS+4DuI2kVeWEE4fsRk=" ];
      };

      sops.secrets.grafana-mcp-token = {
        sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        owner = "twins";
      };

      home-manager.sharedModules = [
        {
          programs.mcp = {
            enable = true;
            servers = {
              nixos.command = lib.getExe pkgs.mcp-nixos;
              grafana = {
                command = lib.getExe pkgs.mcp-grafana;
                # Reading only: no dashboards, alerts or annotations written, no admin.
                args = [
                  "--disable-write"
                  "--disable-admin"
                ];
                env = {
                  GRAFANA_URL = "https://grafana.gatica.one";
                  GRAFANA_SERVICE_ACCOUNT_TOKEN_FILE = config.sops.secrets.grafana-mcp-token.path;
                };
              };
              forgejo = {
                command = lib.getExe pkgs.forgejo-mcp;
                env = {
                  FORGEJO_URL = "https://git.gatica.one";
                  FORGEJO_ACCESS_TOKEN.file = config.sops.secrets.forgejo-read-token.path;
                };
              };
              context7.command = lib.getExe pkgs.context7-mcp;
            };
          };

          programs.claude-code = {
            enable = true;
            package = pkgs.claude-code;
            enableMcpIntegration = true;
            lspServers = {
              rust = {
                command = lib.getExe pkgs.rust-analyzer;
                extensionToLanguage.".rs" = "rust";
              };
              nix = {
                command = lib.getExe pkgs.nixd;
                extensionToLanguage.".nix" = "nix";
              };
            };
          };
        }
      ];
    };
}
