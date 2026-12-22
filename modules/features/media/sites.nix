# modules/features/media/sites.nix
{ config, ... }:
let
  inherit (config.cosmos.media) ports;
  nisaba = config.cosmos.netbird.peers.nisaba.ip;
in
{
  # lugh's side: each page as <app>.gatica.one, proxied to nisaba over NetBird. Private (the owner's devices); the
  # download apps behind Pocket ID, Jellyfin and Seerr with their own accounts, as their apps sign in themselves.
  flake.modules.nixos.media-sites =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # The Jellyfin dashboard: streams and the B50 from media-metrics (node job, host nisaba), bandwidth and CPU from
      # node_exporter, requests and memory from Jellyfin's own /metrics.
      datasource = {
        type = "prometheus";
        uid = "\${datasource}";
      };
      panel =
        id: title: type: gridPos: targets: extra:
        {
          inherit
            id
            title
            type
            gridPos
            datasource
            ;
          targets = lib.imap0 (
            i: t:
            {
              inherit datasource;
              refId = builtins.elemAt [ "A" "B" "C" "D" ] i;
            }
            // t
          ) targets;
        }
        // extra;
      pos = x: y: w: h: {
        inherit
          x
          y
          w
          h
          ;
      };
      nisaba' = ''host="nisaba"'';
      dashboard = pkgs.writeText "jellyfin.json" (
        builtins.toJSON {
          title = "Jellyfin";
          uid = "jellyfin";
          tags = [ "homelab" ];
          time = {
            from = "now-24h";
            to = "now";
          };
          refresh = "30s";
          schemaVersion = 39;
          templating.list = [
            {
              name = "datasource";
              type = "datasource";
              query = "prometheus";
              label = "Data source";
            }
          ];
          panels = [
            (panel 1 "Streams now" "stat" (pos 0 0 4 5) [
              { expr = "sum(jellyfin_streams{${nisaba'}})"; }
            ] { })
            (panel 2 "Transcoding now" "stat" (pos 4 0 4 5) [
              { expr = ''sum(jellyfin_streams{${nisaba'}, method="Transcode"})''; }
            ] { })
            (panel 3 "Library" "stat" (pos 8 0 16 5) [
              {
                expr = "jellyfin_library_items{${nisaba'}}";
                legendFormat = "{{type}}";
              }
            ] { options.textMode = "value_and_name"; })
            (panel 4 "Streams by how they play" "timeseries" (pos 0 5 12 8)
              [
                {
                  expr = "sum by (method) (jellyfin_streams{${nisaba'}})";
                  legendFormat = "{{method}}";
                }
              ]
              {
                fieldConfig.defaults = {
                  unit = "short";
                  custom.stacking.mode = "normal";
                  custom.fillOpacity = 30;
                };
                description = "Direct play sends the file as it is; direct stream repackages it; transcode re-encodes it on the B50.";
              }
            )
            (panel 5 "B50 engines busy" "timeseries" (pos 12 5 12 8)
              [
                {
                  expr = "100 * (1 - rate(xe_gt_idle_residency_ms_total{${nisaba'}}[2m]) / 1000)";
                  legendFormat = "{{gt}}";
                }
              ]
              {
                fieldConfig.defaults = {
                  unit = "percent";
                  min = 0;
                  max = 100;
                };
                description = "Time not idle. gt1-mc is the media engines (decode and encode); gt0-rc is render and compute (tone mapping, scaling).";
              }
            )
            (panel 6 "nisaba sending" "timeseries" (pos 0 13 12 8)
              [
                {
                  expr = ''sum(rate(node_network_transmit_bytes_total{${nisaba'}, device=~"en.*"}[2m])) * 8'';
                  legendFormat = "LAN out";
                }
              ]
              {
                fieldConfig.defaults.unit = "bps";
                description = "Everything nisaba sends on its network port, streams included.";
              }
            )
            (panel 7 "nisaba CPU" "timeseries" (pos 12 13 12 8)
              [
                {
                  expr = ''100 * (1 - avg(rate(node_cpu_seconds_total{${nisaba'}, mode="idle"}[2m])))'';
                  legendFormat = "all cores";
                }
              ]
              {
                fieldConfig.defaults = {
                  unit = "percent";
                  min = 0;
                  max = 100;
                };
              }
            )
            (panel 8 "Jellyfin requests" "timeseries" (pos 0 21 12 8) [
              {
                expr = ''sum(rate(http_requests_received_total{job="jellyfin"}[5m]))'';
                legendFormat = "per second";
              }
              {
                expr = ''histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket{job="jellyfin"}[5m])))'';
                legendFormat = "95th percentile seconds";
              }
            ] { fieldConfig.defaults.unit = "short"; })
            (panel 9 "Jellyfin memory" "timeseries" (pos 12 21 12 8) [
              {
                expr = ''process_working_set_bytes{job="jellyfin"}'';
                legendFormat = "working set";
              }
            ] { fieldConfig.defaults.unit = "bytes"; })
          ];
        }
      );
      site =
        app: extra:
        {
          upstream = "http://${nisaba}:${toString ports.${app}}";
          shared = false;
        }
        // extra;
      # Live numbers on the media cards (Homepage widgets), fetched by lugh's Homepage straight from nisaba over
      # NetBird. The keys are in lugh.yaml (copies of nisaba's where nisaba has one), so a key changed in an app has to be
      # changed there too.
      keyed = app: type: fields: {
        inherit type fields;
        url = "http://${nisaba}:${toString ports.${app}}";
        key = "{{HOMEPAGE_VAR_${lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] app)}_KEY}}";
      };
      widgets = {
        sonarr = keyed "sonarr" "sonarr" [
          "wanted"
          "queued"
          "series"
        ];
        sonarr-anime = keyed "sonarr-anime" "sonarr" [
          "wanted"
          "queued"
          "series"
        ];
        radarr = keyed "radarr" "radarr" [
          "missing"
          "queued"
          "movies"
        ];
        radarr-anime = keyed "radarr-anime" "radarr" [
          "missing"
          "queued"
          "movies"
        ];
        # Bookshelf is a Readarr fork and answers Readarr's API.
        bookshelf = keyed "bookshelf" "readarr" [
          "wanted"
          "queued"
          "books"
        ];
        # Whisparr v3 is built on Radarr and answers Radarr's API.
        whisparr = keyed "whisparr" "radarr" [
          "missing"
          "queued"
          "movies"
        ];
        bazarr = keyed "bazarr" "bazarr" [
          "missingEpisodes"
          "missingMovies"
        ];
        bazarr-anime = keyed "bazarr-anime" "bazarr" [
          "missingEpisodes"
          "missingMovies"
        ];
        seerr = keyed "seerr" "seerr" [
          "pending"
          "processing"
          "completed"
        ];
        # Homepage has no Shoko widget: its dashboard stats, unrecognised files (ones to link by hand) among them.
        shoko = {
          type = "customapi";
          url = "http://${nisaba}:${toString ports.shoko}/api/v3/Dashboard/Stats";
          headers.apikey = "{{HOMEPAGE_VAR_SHOKO_KEY}}";
          mappings = [
            {
              field = "FileCount";
              label = "Files";
              format = "number";
            }
            {
              field = "SeriesCount";
              label = "Series";
              format = "number";
            }
            {
              field = "UnrecognizedFiles";
              label = "Unrecognised";
              format = "number";
            }
          ];
        };
        prowlarr = keyed "prowlarr" "prowlarr" [
          "numberOfGrabs"
          "numberOfQueries"
          "numberOfFailGrabs"
        ];
        sabnzbd = keyed "sabnzbd" "sabnzbd" [
          "rate"
          "queue"
          "timeleft"
        ];
        jellyfin =
          keyed "jellyfin" "jellyfin" [
            "movies"
            "series"
            "episodes"
          ]
          // {
            # What's playing now, under the counts; the counts need enableBlocks. Version 2 calls Jellyfin's current
            # paths with the key in a header: the default /emby/ paths answer 404 here, and put the key in the log.
            version = 2;
            enableBlocks = true;
            enableNowPlaying = true;
          };
      };
      download = app: name: description: healthPath: {
        name = app;
        value = site app {
          sso = true;
          inherit healthPath;
          # The sign-in bypass matches the path alone, so SABnzbd's probe (a query) needs its path opened too. Its
          # API answers nothing but the version without the key.
          ssoBypass = lib.optional (app == "sabnzbd") "/api";
          websockets = true;
          homepage = {
            inherit name description;
            group = "Downloads";
            widget = widgets.${app} or null;
            # The anime pair show as their parent's name with a small "anime" pill (homepage.nix).
            tag = if lib.hasSuffix "-anime" app then "anime" else null;
            # Bookshelf is a Readarr fork, with no icon of its own in the set; the anime pair look like their parents.
            icon =
              {
                bookshelf = "readarr.png";
                sonarr-anime = "sonarr.png";
                radarr-anime = "radarr.png";
                bazarr-anime = "bazarr.png";
              }
              .${app} or "${app}.png";
          };
        };
      };
    in
    {
      # Jellyfin's metrics, straight from nisaba over NetBird (CosmosMediaProxy has its port).
      services.prometheus.scrapeConfigs = [
        {
          job_name = "jellyfin";
          static_configs = [
            {
              targets = [ "nisaba.netbird.cloud:${toString ports.jellyfin}" ];
              labels.host = "nisaba";
            }
          ];
        }
      ];
      observability.dashboards = [
        {
          name = "jellyfin.json";
          path = dashboard;
        }
      ];

      sops.secrets = lib.genAttrs (map (app: "${app}-api-key") (builtins.attrNames widgets)) (_: {
        sopsFile = ../../../secrets/lugh.yaml;
      });
      sops.templates."homepage-media.env".content = lib.concatMapStrings (app: ''
        HOMEPAGE_VAR_${lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] app)}_KEY=${
          config.sops.placeholder."${app}-api-key"
        }
      '') (builtins.attrNames widgets);
      services.homepage-dashboard.environmentFiles = [ config.sops.templates."homepage-media.env".path ];

      web.sites = {
        jellyfin = site "jellyfin" {
          healthPath = "/health";
          # Live updates and playback state over WebSockets; streams pass through as they come, and posters and
          # subtitles can be uploaded.
          websockets = true;
          extraConfig = ''
            proxy_buffering off;
            client_max_body_size 20M;
          '';
          homepage = {
            name = "Jellyfin";
            group = "Library";
            icon = "jellyfin.png";
            description = "Movies, TV and anime";
            widget = widgets.jellyfin;
          };
        };
        # Signed in with Jellyfin accounts.
        seerr = site "seerr" {
          healthPath = "/api/v1/status";
          homepage = {
            name = "Seerr";
            group = "Library";
            icon = "jellyseerr.png";
            description = "Request movies and shows";
            widget = widgets.seerr;
          };
        };
      }
      // builtins.listToAttrs [
        (download "sonarr" "Sonarr" "TV series" "/ping")
        (download "sonarr-anime" "Sonarr Anime" "Anime series" "/ping")
        (download "radarr" "Radarr" "Movies" "/ping")
        (download "radarr-anime" "Radarr Anime" "Anime films" "/ping")
        (download "whisparr" "Whisparr" "Adult films and scenes" "/ping")
        (download "prowlarr" "Prowlarr" "Indexers" "/ping")
        (download "bookshelf" "Bookshelf" "Books" "/ping")
        (download "bazarr" "Bazarr" "Subtitles" "/api/system/ping")
        (download "bazarr-anime" "Bazarr Anime" "Anime subtitles" "/api/system/ping")
        (download "sabnzbd" "SABnzbd" "Usenet downloads" "/api?mode=version")
        (download "shoko" "Shoko" "Anime metadata from AniDB" "/api/v3/Init/Status")
      ];
    };
}
