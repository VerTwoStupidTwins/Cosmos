# modules/hosts/lugh/proxy-test.nix
# Test NetBird's browser sign-in without forwarding requests to any application.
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
        probe = pkgs.writeText "proxy-test.conf" ''
          daemon off;
          pid nginx.pid;
          error_log stderr;
          events {}
          http {
            access_log off;
            server_tokens off;
            server {
              listen ${address}:${toString port};
              add_header Cache-Control no-store always;
              location = / {
                default_type text/plain;
                return 200 "Cosmos NetBird proxy test OK\n";
              }
              location / { return 404; }
            }
          }
        '';
      in
      {
        networking.firewall.interfaces."nb-wt0".allowedTCPPorts = [ port ];

        # NetBird can acquire its address late at boot. Retry independently so the
        # normal nginx serving the private sites never waits for the mesh.
        systemd.services.proxy-test = {
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "proxy-test";
            ExecStart = "${pkgs.nginx}/bin/nginx -p /run/proxy-test/ -e stderr -c ${probe}";
            Restart = "on-failure";
            RestartSec = "15s";
          };
        };
      }
    )
  ];
}
