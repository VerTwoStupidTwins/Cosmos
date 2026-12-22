# modules/features/observability/grafana.nix
{ config, ... }:
let
  ports = config.cosmos.observabilityPorts;
in
{
  flake.modules.nixos.observability =
    { config, pkgs, ... }:
    let
      # Dashboards from grafana.com, pinned, plus those other modules add (observability.dashboards). Each chooses its
      # data source with a template variable.
      dashboards = pkgs.linkFarm "grafana-dashboards" (
        config.observability.dashboards
        ++ [
          {
            name = "node-exporter-full.json";
            path = pkgs.fetchurl {
              url = "https://grafana.com/api/dashboards/1860/revisions/46/download";
              hash = "sha256-5Y3cXcU11MkB+U2pZIvD49Wue2946Y4YW86LKJlhzqM=";
            };
          }
          # Determinate's Nix dashboard (commands, cache hits, failures, build time), TraceQL on the Tempo data source
          # (uid tempo). From github.com/DeterminateSystems/determinate-nix-opentelemetry-grafana-example,
          # config/grafana/provisioning/dashboards/nix.json, at main of 2026-12-03.
          # Its two cache panels count a download as a SubstitutionGoal span with nix.build.status = Substituted, which
          # our Determinate Nix (3.x, Nix 2.35) never sets, so they showed no downloads and a 0% hit rate. A download is
          # a Substitute span here (one per path copied from a cache, with its nix.substituter); seen 2026-12-12, 26 of
          # them beside 805 builds in a day. The query and the series' rename change to match.
          {
            name = "determinate-nix.json";
            path =
              pkgs.runCommand "determinate-nix.json"
                {
                  nativeBuildInputs = [ pkgs.jq ];
                  src = pkgs.fetchurl {
                    url = "https://raw.githubusercontent.com/DeterminateSystems/determinate-nix-opentelemetry-grafana-example/d6bad2dd6ae2965157e79c6fd19e29e0a97e9f2e/config/grafana/provisioning/dashboards/nix.json";
                    hash = "sha256-4sQAr8RSUGLId6j2diUtKS9aCIPN8UxPukIpJhoKpvs=";
                  };
                }
                ''
                  substitute $src $out \
                    --replace-fail '(name = \"SubstitutionGoal\" && span.nix.build.status = \"Substituted\")' \
                      '(name = \"Substitute\" && status != error)' \
                    --replace-fail '".*SubstitutionGoal.*"' '".*Substitute.*"'
                  # For the homepage's Builds row (homepage.nix): the cache hit rate in plain text, since lugh builds
                  # every host's own configuration and a low rate (4% on 2026-12-12) is normal here, not an alarm; and
                  # failed builds as one number (a copy of panel 3's stat), 0 on a good day and red from 1, instead of
                  # two empty frames.
                  jq '
                    (.panels[] | select(.id == 2) | .fieldConfig.defaults.color) = { mode: "fixed", fixedColor: "text" }
                    | (.panels[] | select(.id == 2) | .options.colorMode) = "none"
                    | .panels += [
                        (.panels[] | select(.id == 3)
                          | .id = 50
                          | .title = "Failed builds"
                          | .gridPos = { x: 0, y: 99, w: 6, h: 4 }
                          | .targets[0].query = "{ name = \"Build\" && status = error } | count_over_time()"
                          | .fieldConfig.defaults.unit = "none"
                          | .fieldConfig.defaults.noValue = "0"
                          | .fieldConfig.defaults.color = { mode: "thresholds" }
                          | .fieldConfig.defaults.thresholds = {
                              mode: "absolute",
                              steps: [ { color: "text", value: null }, { color: "#ec2c5b", value: 1 } ]
                            })
                      ]
                  ' $out > patched.json
                  mv patched.json $out
                '';
          }
          {
            name = "nvidia-gpu.json";
            path = pkgs.fetchurl {
              url = "https://grafana.com/api/dashboards/14574/revisions/19/download";
              hash = "sha256-N0GyDIMaG1NW9K4gMZvQaHUqjDnEosUMaYo0mCqSGxc=";
            };
          }
        ]
      );

      secretFile = name: "$__file{${config.sops.secrets.${name}.path}}";
      hostSecrets = ../../../secrets/${config.networking.hostName}.yaml;
    in
    {
      sops.secrets = {
        grafana-admin-password = {
          sopsFile = hostSecrets;
          owner = "grafana";
        };
        grafana-oidc-secret = {
          sopsFile = hostSecrets;
          owner = "grafana";
        };
        grafana-secret-key = {
          sopsFile = hostSecrets;
          owner = "grafana";
        };
        grafana-admin-email = {
          sopsFile = hostSecrets;
          owner = "grafana";
        };
      };

      services.grafana = {
        enable = true;
        settings = {
          server = {
            http_addr = "127.0.0.1";
            http_port = ports.grafana;
            domain = "grafana.gatica.one";
            root_url = "https://grafana.gatica.one/";
          };
          security = {
            admin_user = "twins";
            # Pocket ID's address for twins, so its sign-in finds this account instead of trying to make another
            # "twins". Only used when the admin is first created; the live one was changed to it on 2026-11-22. The
            # address stays out of this public repo (grafana-admin-email).
            admin_email = secretFile "grafana-admin-email";
            admin_password = secretFile "grafana-admin-password";
            secret_key = secretFile "grafana-secret-key";
            # The homepage frames a few panels (homepage.nix); the session cookie stays SameSite=lax, which
            # home.gatica.one still gets, being the same site.
            allow_embedding = true;
          };
          users.allow_sign_up = false;
          # Sign-in with Pocket ID (identity.nix): its Grafana client only lets the cosmos group in, and they're Grafana
          # admins. It signs in on its own; the local admin above is the way in when Pocket ID is down, at
          # /login?disableAutoLogin=true.
          auth.oauth_allow_insecure_email_lookup = true;
          # The sign-in token is renewed daily, not every 10 minutes. The homepage's framed panels load together; when
          # the token was due they all renewed it at once, one won, and the rest lost their panel and showed Grafana's
          # home page instead (seen 2026-12-12 on the AI tab). A frame can still land on a renewal once a day; a reload
          # fixes it. Grafana answers only on NetBird, behind Pocket ID.
          auth.token_rotation_interval_minutes = 1440;
          "auth.generic_oauth" = {
            enabled = true;
            name = "Pocket ID";
            auto_login = true;
            client_id = "a239d743-0fed-436e-8501-ab6d66910aaa";
            client_secret = secretFile "grafana-oidc-secret";
            scopes = "openid email profile groups";
            auth_url = "https://id.gatica.one/authorize";
            token_url = "https://id.gatica.one/api/oidc/token";
            api_url = "https://id.gatica.one/api/oidc/userinfo";
            signout_redirect_url = "https://id.gatica.one/api/oidc/end-session";
            use_pkce = true;
            login_attribute_path = "preferred_username";
            name_attribute_path = "name";
            email_attribute_path = "email";
            groups_attribute_path = "groups";
            role_attribute_path = "contains(groups[*], 'cosmos') && 'GrafanaAdmin' || 'None'";
            role_attribute_strict = true;
            allow_assign_grafana_admin = true;
            allow_sign_up = true;
          };
          analytics = {
            reporting_enabled = false;
            check_for_updates = false;
            check_for_plugin_updates = false;
          };
        };
        provision = {
          enable = true;
          datasources.settings.datasources = [
            {
              name = "Prometheus";
              uid = "prometheus";
              type = "prometheus";
              url = "http://127.0.0.1:${toString ports.prometheus}";
              isDefault = true;
            }
            {
              name = "Loki";
              uid = "loki";
              type = "loki";
              url = "http://127.0.0.1:${toString ports.loki}";
            }
            {
              name = "Pyroscope";
              uid = "pyroscope";
              type = "grafana-pyroscope-datasource";
              url = "http://127.0.0.1:${toString ports.pyroscope}";
            }
            {
              name = "Tempo";
              uid = "tempo";
              type = "tempo";
              url = "http://127.0.0.1:${toString ports.tempo}";
            }
          ];
          dashboards.settings.providers = [
            {
              name = "homelab";
              options.path = dashboards;
            }
          ];
        };
      };
    };
}
