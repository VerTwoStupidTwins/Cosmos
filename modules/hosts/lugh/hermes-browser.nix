# modules/hosts/lugh/hermes-browser.nix
# Keep the NetBird browser gateway separate from the private sites.
{ config, ... }:
let
  address = config.cosmos.netbird.peers.lugh.ip;
  port = 18800;
in
{
  hosts.lugh.imports = [
    (
      { pkgs, ... }:
      let
        gateway = pkgs.writeText "hermes-browser.conf" ''
          daemon off;
          pid nginx.pid;
          error_log stderr;
          events {}
          http {
            access_log off;
            server_tokens off;
            ${builtins.replaceStrings [ "@address@" "@port@" ] [ "${address}:${toString port}" "8799" ] (
              builtins.readFile ./hermes-browser.conf
            )}
          }
        '';
      in
      {
        # Blocky already resolves the public name to Lugh on the mesh. Send
        # those browsers to the private login without carrying URL tokens.
        services.nginx.virtualHosts."roam.gatica.one" = {
          useACMEHost = "gatica.one";
          forceSSL = true;
          locations."/".return = "302 https://hermes.gatica.one/";
        };

        networking.firewall.interfaces."nb-wt0".allowedTCPPorts = [ port ];

        # NetBird can acquire its address late at boot. Retry independently so the
        # normal nginx serving the private sites never waits for the mesh.
        systemd.services.hermes-browser = {
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "hermes-browser";
            ExecStart = "${pkgs.nginx}/bin/nginx -p /run/hermes-browser/ -e stderr -c ${gateway}";
            Restart = "on-failure";
            RestartSec = "15s";
          };
        };
      }
    )
  ];
}
