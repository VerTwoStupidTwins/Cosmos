# modules/features/hermes/mcp.nix
# Only the read-only Grafana tools should be exposed to the agent.
{ agentTools, ... }:
{
  flake.modules.nixos.hermes =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # Metrics, alerts and logs from every host (agent-tools/observe), read from the observability stack on lugh.
      inherit (agentTools pkgs) observe;
    in
    {
      services.hermes-agent = {
        # Our tools, each a Rust MCP server over stdio. Hermes names their tools mcp__<server>__<tool>.
        # Monitor and observe expose read-only diagnostics. NetBird manages its own MCP settings.
        mcpServers.observe.command = lib.getExe observe;
        mcpServers.monitor = {
          command = lib.head config.monitor.command;
          args = lib.tail config.monitor.command;
        };
        # From nixpkgs, for every model Hermes uses (ChatGPT's research and design subagents get them too, through Hermes).
        # Context7 sends library documentation queries to Upstash. Forgejo has its own module.
        mcpServers.nixos.command = lib.getExe pkgs.mcp-nixos;
        mcpServers.grafana = {
          command = lib.getExe pkgs.mcp-grafana;
          args = [
            "--disable-write"
            "--disable-admin"
          ];
          env = {
            GRAFANA_URL = "https://grafana.gatica.one";
            GRAFANA_SERVICE_ACCOUNT_TOKEN_FILE = config.sops.secrets.grafana-mcp-token.path;
          };
        };
        # It takes its token only from the environment or its arguments.
        mcpServers.context7.command = lib.getExe pkgs.context7-mcp;
      };
    };

}
