# modules/features/coding-agents.nix: Codex on the desktops.
{ inputs, ... }:
{
  # Codex with MCP servers for the homelab: NixOS options and packages (mcp-nixos), Grafana's metrics, logs and
  # dashboards, read-only (a Viewer service account, mcp-desktops), the repos and CI on git.gatica.one (the read token
  # repo sync uses), and current library docs (context7, Upstash's service: what's looked up leaves the house). Claude
  # Code was here too until the owner's Claude subscription ended; Codex runs on their ChatGPT one.
  #
  # The servers are in ~/.config/mcp/mcp.json (programs.mcp), which other MCP clients can read too; secrets are read
  # from sops files when a server starts, never written into the store.
  flake.modules.nixos.coding-agents =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      agents = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system};
    in
    {
      # Codex comes from numtide's llm-agents.nix, which follows each release within a day (nixpkgs ran two Codex
      # releases behind when this was written). It is taken as built against that flake's own nixpkgs, not through
      # its overlay, so it comes from numtide's cache rather than being built here.
      nix.settings = {
        substituters = [ "https://cache.numtide.com" ];
        trusted-public-keys = [ "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=" ];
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

          # Signed in once per user with `codex login` (ChatGPT account); the login stays in ~/.codex. Codex writes
          # runtime state (such as trusted project directories) back into config.toml, which fails if Home Manager
          # symlinks it straight into the read-only Nix store.
          programs.codex = {
            enable = true;
            package = agents.codex;
            enableMcpIntegration = true;
            mutableSettings = true;
          };
        }
      ];
    };
}
