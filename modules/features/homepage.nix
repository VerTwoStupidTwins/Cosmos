# modules/features/homepage.nix
{ config, lib, ... }:
let
  # Every host lugh watches, for a card each (CPU, memory, root disk, uptime from Prometheus).
  hosts = builtins.attrNames config.hosts;
  # The sites' subsections (web.sites.<name>.homepage.group), each on a tab below.
  groups = [
    "Hermes"
    "Everyday"
    "Home & auto"
    "Library"
    "Downloads"
    "Tools"
    "Infrastructure"
  ];
in
{
  # The start page, home.gatica.one on lugh, behind Pocket ID: a card for every site that has a homepage entry
  # (web.sites.<name>.homepage) with a live up/down dot from its health path, the hosts from Prometheus, and Blocky's
  # day. Nothing here is set by hand in its UI; it's all this file and the sites' own entries.
  flake.modules.nixos.homepage =
    { config, pkgs, ... }:
    let
      port = 8082;
      themeDir = "/var/lib/home-theme";
      prometheus = "http://127.0.0.1:${toString config.services.prometheus.port}";
      percent = {
        type = "percent";
        options.maximumFractionDigits = 0;
      };
      metric = label: query: format: { inherit label query format; };
      mbps = {
        type = "number";
        options.maximumFractionDigits = 0;
        suffix = " Mbps";
      };

      sites = lib.filterAttrs (_: site: site.homepage != null) config.web.sites;
      hrefOf = name: site: "https://${name}.gatica.one${site.homepage.path}";
      card = name: site: {
        ${site.homepage.name} = {
          href = hrefOf name site;
          inherit (site.homepage) icon description;
          siteMonitor = "https://${name}.gatica.one${site.healthPath}";
        }
        # A tagged card gets an id, for the short name and pill drawn over it (homepage.css, tagCSS below).
        // lib.optionalAttrs (site.homepage.tag != null) { id = "tag-${name}"; }
        // lib.optionalAttrs (site.homepage.widget != null) { inherit (site.homepage) widget; };
      };
      tagged = lib.filterAttrs (_: site: site.homepage.tag != null) sites;
      tagCSS = lib.concatStrings (
        lib.mapAttrsToList (name: site: ''
          #tag-${name} .service-name::before { content: "${lib.removeSuffix " ${lib.toSentenceCase site.homepage.tag}" site.homepage.name}"; }
          #tag-${name} .service-name::after { content: "${site.homepage.tag}"; }
        '') tagged
      );
      siteGroup =
        group:
        let
          members = lib.filterAttrs (_: site: site.homepage.group == group) sites;
        in
        lib.optional (members != { }) { ${group} = lib.mapAttrsToList card members; };

      # What each host is for, on its card (instead of its address).
      roles = {
        lugh = "Infrastructure server";
        nabu = "LLM server";
        odin = "Main laptop";
        tenjin = "Note-taking laptop";
        brigid = "Home desktop";
        nisaba = "NAS";
        kuebiko = "Camera recorder";
      };
      # Each host's icon (assets/hosts/<host>/icon.svg), gathered on their own so lugh doesn't carry the portraits, and
      # served below; the NixOS logo for a host without one.
      iconOf = host: ../../assets/hosts + "/${host}/icon.svg";
      icons = pkgs.linkFarm "host-icons" (
        map
          (host: {
            name = "${host}.svg";
            path = iconOf host;
          })
          (
            lib.filter (host: builtins.pathExists (iconOf host)) (
              builtins.attrNames (builtins.readDir ../../assets/hosts)
            )
          )
      );
      hostCard = host: {
        ${host} = {
          icon = if builtins.pathExists (iconOf host) then "/host-icons/${host}.svg" else "nixos.png";
          # A click opens kitty with SSH to the host, on the desktops (modules/desktop/host-ssh.nix handles the link);
          # in this tab, as there's no page to open.
          href = "cosmos-ssh://${host}";
          target = "_self";
          description = roles.${host} or "";
          widget = {
            type = "prometheusmetric";
            url = prometheus;
            refreshInterval = 30000;
            metrics = [
              (metric "CPU" ''100 * (1 - avg(rate(node_cpu_seconds_total{host="${host}", mode="idle"}[5m])))''
                percent
              )
              (metric "RAM"
                ''100 * (1 - node_memory_MemAvailable_bytes{host="${host}"} / node_memory_MemTotal_bytes{host="${host}"})''
                percent
              )
              (metric "Disk"
                ''100 * (1 - node_filesystem_avail_bytes{host="${host}", mountpoint="/"} / node_filesystem_size_bytes{host="${host}", mountpoint="/"})''
                percent
              )
              (metric "Up" ''(time() - node_boot_time_seconds{host="${host}"}) / 86400'' {
                type = "number";
                options.maximumFractionDigits = 1;
                suffix = " d";
              })
            ];
          };
        };
      };

      blocky = {
        Blocky = {
          icon = "blocky.png";
          description = "DNS on lugh and nabu, last 24 hours";
          widget = {
            type = "prometheusmetric";
            url = prometheus;
            refreshInterval = 60000;
            metrics = [
              (metric "Queries" "sum(increase(blocky_query_total[24h]))" {
                type = "number";
                options.maximumFractionDigits = 0;
              })
              (metric "Blocked"
                ''100 * sum(increase(blocky_response_total{response_type="BLOCKED"}[24h])) / sum(increase(blocky_response_total[24h]))''
                percent
              )
              (metric "Cached"
                "100 * sum(rate(blocky_cache_hits_total[24h])) / (sum(rate(blocky_cache_hits_total[24h])) + sum(rate(blocky_cache_misses_total[24h])))"
                percent
              )
              (metric "Servers" ''sum(up{job="blocky"})'' { type = "number"; })
            ];
          };
        };
      };

      # Which provider the house is going out through, from lugh's internet monitor (internet.nix), with the AS
      # number trimmed off. prometheusmetric only shows values, so this reads the label through Prometheus's API.
      internet = {
        Internet = {
          icon = "mdi-web";
          href = "https://grafana.gatica.one/d/internet";
          description = "Checked every 5 minutes";
          widgets = [
            {
              type = "customapi";
              # label_replace(internet_provider_info, "provider", "$1", "provider", "AS[0-9]+ (.+)"), URL-encoded.
              url = "${prometheus}/api/v1/query?query=label_replace(internet_provider_info%2C%22provider%22%2C%22%241%22%2C%22provider%22%2C%22AS%5B0-9%5D%2B%20(.%2B)%22)";
              refreshInterval = 60000;
              mappings = [
                {
                  label = "ISP";
                  field = "data.result.0.metric.provider";
                }
              ];
            }
            # The last speed test (internet.nix runs it on the main line only), in tiles under the provider.
            {
              type = "prometheusmetric";
              url = prometheus;
              refreshInterval = 60000;
              metrics = [
                (metric "Down" "max(internet_speedtest_download_bits_per_second) / 1e6" mbps)
                (metric "Up" "max(internet_speedtest_upload_bits_per_second) / 1e6" mbps)
                (metric "Latency" "1000 * max(internet_speedtest_latency_seconds)" {
                  type = "number";
                  options.maximumFractionDigits = 0;
                  suffix = " ms";
                })
              ];
            }
          ];
        };
      };

      # Graphs: panels of provisioned Grafana dashboards, by uid and panel id, framed. Grafana allows embedding
      # (observability.nix), and its sign-in cookie comes along because home. and grafana. are the same site.
      graph = dashboard: name: description: panelId: {
        ${name} = {
          icon = "grafana.png";
          href = "https://grafana.gatica.one/d/${dashboard}?viewPanel=panel-${toString panelId}";
          inherit description;
          widget = {
            type = "iframe";
            name = "${dashboard}-${toString panelId}";
            src = "https://grafana.gatica.one/d-solo/${dashboard}/${dashboard}?orgId=1&panelId=${toString panelId}&from=now-24h&to=now&theme=dark&refresh=5m";
            loadingStrategy = "lazy";
          };
        };
      };
      # The AI tab: Hermes' dashboard (hermes-dashboard.nix) beside its card, and the models' (model-metrics.nix).
      hermesGraphs = [
        (graph "hermes" "Tokens per minute" "Read and written, by model" 36)
        (graph "hermes" "Time to first token" "How long a streamed reply takes to start" 11)
      ];
      # Which models did the day's work on nabu, in tokens. (Its loaded-models timeline was tried first: every model
      # stays loaded, so it was a wall of green.)
      modelWork = [
        (lib.recursiveUpdate (graph "models" "Work by model" "Tokens on nabu, last 24 hours" 6) {
          "Work by model".widget.classes = "h-44";
        })
      ];
      modelGraphs = [
        (graph "models" "Tokens written per second" "llama.cpp on nabu, last 24 hours" 2)
        (graph "models" "Generation speed while writing" "Speed while writing, not counting idle time" 4)
      ];

      # A graph with a single number (a Grafana stat panel), in a shorter frame.
      stat =
        dashboard: name: description: panelId:
        lib.recursiveUpdate (graph dashboard name description panelId) { ${name}.widget.classes = "h-32"; };

      # The Homelab tab. Health: what's wrong right now, everywhere, from Prometheus and Alertmanager. Builds: what Nix
      # has been doing on every host, from Determinate Nix's traces in Tempo, as Determinate's own dashboard shows them
      # (determinate.nix, observability.nix).
      count = {
        type = "number";
        options.maximumFractionDigits = 0;
      };
      promList = query: "${prometheus}/api/v1/query?query=${lib.escapeURL query}";
      health = {
        "Right now" = {
          icon = "mdi-heart-pulse";
          href = "https://alertmanager.gatica.one";
          description = "Every host and site";
          widget = {
            type = "prometheusmetric";
            url = prometheus;
            refreshInterval = 30000;
            metrics = [
              (metric "Alerts" ''count(ALERTS{alertstate="firing"}) or vector(0)'' count)
              (metric "Failed units" ''count(node_systemd_unit_state{state="failed"} == 1) or vector(0)'' count)
              (metric "Sites down" "count(probe_success == 0) or vector(0)" count)
              (metric "Scrapes down" "count(up == 0) or vector(0)" count)
            ];
          };
        };
      };
      # Lists from Prometheus's own answer (its data.result), one line a series; an empty list is good news.
      problems = name: icon: description: query: itemName: itemLabel: {
        ${name} = {
          inherit icon description;
          href = "https://grafana.gatica.one/explore";
          widget = {
            type = "customapi";
            url = promList query;
            refreshInterval = 60000;
            display = "dynamic-list";
            mappings = {
              items = "data.result";
              name = itemName;
              label = itemLabel;
            };
          };
        };
      };
      failedUnits =
        problems "Failed services" "mdi-cog-off-outline" "systemd units that failed, on any host"
          ''node_systemd_unit_state{state="failed"} == 1''
          "metric.name"
          "metric.host";
      sitesDown =
        problems "Not answering" "mdi-lan-disconnect" "Sites and hosts the probes can't reach"
          "probe_success == 0"
          "metric.instance"
          "metric.job";
      buildStats = [
        (stat "determinate-nix" "Nix commands" "On every host, last 24 hours" 17)
        (stat "determinate-nix" "Cache hit rate" "Store paths downloaded, not built" 2)
        (stat "determinate-nix" "Time spent building" "Builder time, last 24 hours" 3)
        # Added to the dashboard by observability.nix: 0 on a good day, red from 1.
        (stat "determinate-nix" "Failed builds" "Last 24 hours" 50)
      ];
      buildGraphs = [
        (graph "determinate-nix" "Where store paths came from" "Downloaded from a cache, or built here" 4)
        (graph "determinate-nix" "Build time by package" "The ten that took longest, last 24 hours" 10)
      ];

      # Pinned on Home: the sites opened most, as icons (bookmarks), by site name. Their cards stay on their tabs.
      pinned = [
        "hermes"
        "jellyfin"
        "grafana"
        "git"
        "rss"
        "frigate"
        "seerr"
        "garage"
      ];
      # An outside link: name, icon, address and what it's for.
      link =
        fields:
        let
          at = builtins.elemAt fields;
        in
        {
          ${at 0} = [
            {
              icon = at 1;
              href = at 2;
              description = at 3;
            }
          ];
        };
      pin = name: {
        ${sites.${name}.homepage.name} = [
          {
            inherit (sites.${name}.homepage) icon;
            href = hrefOf name sites.${name};
          }
        ];
      };

      # The home router's own admin page. The link is a LAN address, so it only opens from a device on the home
      # network. lugh's pings to it (internet.nix) give the numbers, so the card shows whether the router is answering.
      router = "10.77.10.1";
      routerCard = {
        Router = {
          icon = "mdi-router-wireless";
          href = "http://${router}";
          description = "Admin page, on the home network only";
          widget = {
            type = "prometheusmetric";
            url = prometheus;
            refreshInterval = 30000;
            metrics = [
              (metric "Ping"
                ''1000 * histogram_quantile(0.5, sum by (le) (rate(smokeping_response_duration_seconds_bucket{host="${router}"}[5m])))''
                {
                  type = "number";
                  options.maximumFractionDigits = 1;
                  suffix = " ms";
                }
              )
              (metric "Loss"
                ''100 * (1 - sum(rate(smokeping_response_duration_seconds_count{host="${router}"}[5m])) / sum(rate(smokeping_requests_total{host="${router}"}[5m])))''
                percent
              )
            ];
          };
        };
      };

      # Alerts firing now and not silenced, from Alertmanager: one line each, its summary and severity.
      alerts = {
        "Firing alerts" = {
          icon = "alertmanager.png";
          href = "https://alertmanager.gatica.one";
          description = "Firing, not silenced";
          widget = {
            type = "customapi";
            url = "http://127.0.0.1:${toString config.services.prometheus.alertmanager.port}/api/v2/alerts?active=true&silenced=false&inhibited=false";
            refreshInterval = 30000;
            display = "dynamic-list";
            mappings = {
              name = "annotations.summary";
              label = "labels.severity";
              target = "https://alertmanager.gatica.one/#/alerts";
            };
          };
        };
      };

      # The tabs, in order, and the groups on each, in order (services and bookmark groups alike), each with its
      # layout. Homepage keeps a list's order; an attrset would come out alphabetical. A group on no tab would show
      # on every tab. A row spans the page in that many columns; the bookmark groups sit side by side, as icons.
      row = name: columns: {
        inherit name;
        layout = {
          style = "row";
          inherit columns;
        };
      };
      # A group without its heading, for the alert strip.
      bare = name: lib.recursiveUpdate (row name 1) { layout.header = false; };
      side = name: {
        inherit name;
        layout.iconsOnly = true;
      };
      # Each tab is a use case (the Direction D design, 2026-12-12): Home is the daily glance, the rest by what they're for.
      tabs = [
        {
          name = "Home";
          groups = [
            # First, under the tabs: one quiet line when nothing fires, amber with the alerts when something does
            # (homepage.css, #home-alerts).
            (bare "Alerts")
            (row "Systems" 3)
            (side "Pinned")
          ];
        }
        {
          name = "AI";
          groups = [
            (row "Hermes" 3)
            (row "Models" 1)
            # The models' speed, under their timeline without a heading of its own.
            (lib.recursiveUpdate (row "Speed" 2) { layout.header = false; })
          ];
        }
        {
          name = "Media";
          groups = [
            (row "Library" 3)
            (row "Downloads" 3)
          ];
        }
        {
          name = "Life";
          groups = [
            (row "Everyday" 3)
            (row "Home & auto" 3)
          ];
        }
        # Everything about how the lab is doing, in one place: what's wrong now, the network, what Nix built, and the
        # tools and services that run the lab (Monitoring and Infrastructure were tabs of their own until 2026-12-12).
        {
          name = "Homelab";
          groups = [
            (row "Health" 1)
            # Firing alerts, failed services and what isn't answering, each shown only while it lists something
            # (homepage.css): on a good day the counts above say it all.
            (lib.recursiveUpdate (row "Problems" 3) { layout.header = false; })
            (row "Network" 3)
            (row "Builds" 4)
            (row "Build activity" 2)
            (row "Tools" 4)
            (row "Infrastructure" 4)
          ];
        }
        {
          name = "Links";
          groups = [
            (row "Every site" 5)
            {
              name = "Cosmos";
              layout = { };
            }
            {
              name = "Nix";
              layout = { };
            }
            {
              name = "Media";
              layout = { };
            }
          ];
        }
      ];
      tabGroups = lib.concatMap (tab: map (group: group.name) tab.groups) tabs;

      # The desktop's palette (tenjin puts it at /theme.css, home-theme.nix) mapped onto Homepage's ten-step
      # scale, so the page recolours with the wallpaper. Before any palette arrives, Homepage's slate applies.
      scale = {
        "50" = "base07";
        "100" = "base07";
        "200" = "base06";
        "300" = "base05";
        "400" = "base04";
        "500" = "base04";
        "600" = "base03";
        "700" = "base02";
        "800" = "base01";
        "900" = "base00";
        logo-start = "accent";
        logo-stop = "base03";
      };
      slate = {
        "50" = "248 250 252";
        "100" = "241 245 249";
        "200" = "226 232 240";
        "300" = "203 213 225";
        "400" = "148 163 184";
        "500" = "100 116 139";
        "600" = "71 85 105";
        "700" = "51 65 85";
        "800" = "30 41 59";
        "900" = "15 23 42";
        logo-start = "148 163 184";
        logo-stop = "51 65 85";
      };
    in
    {
      # HOMEPAGE_VAR_WEATHER_{LABEL,LATITUDE,LONGITUDE}: the weather's place, kept out of the repo.
      sops.secrets.homepage-env.sopsFile = ../../secrets/${config.networking.hostName}.yaml;

      services.homepage-dashboard = {
        enable = true;
        listenPort = port;
        environmentFiles = [ config.sops.secrets.homepage-env.path ];
        allowedHosts = "home.gatica.one";
        settings = {
          title = "Cosmos";
          theme = "dark";
          color = "slate";
          headerStyle = "clean";
          hideVersion = true;
          statusStyle = "dot";
          quicklaunch = {
            searchDescriptions = true;
            showSearchSuggestions = true;
            provider = "duckduckgo";
          };
          layout = lib.concatMap (
            tab:
            map (group: {
              ${group.name} = group.layout // {
                tab = tab.name;
              };
            }) tab.groups
          ) tabs;
        };
        services =
          let
            sited = lib.mergeAttrsList (lib.concatMap siteGroup groups);
            all = sited // {
              Systems = map hostCard hosts;
              # The same list as Homelab's, as a strip; its id is what homepage.css styles.
              Alerts = [
                {
                  Alerts = alerts."Firing alerts" // {
                    id = "home-alerts";
                  };
                }
              ];
              # Hermes' card carries its last 24 hours (hermes-dashboard.nix's metrics). Its metrics only update while
              # it works, so each is an increase over the day rather than a value now.
              Hermes =
                map (
                  entry:
                  lib.mapAttrs (
                    _: service:
                    service
                    // {
                      # Six tiles in two rows of three, larger than a host's (homepage.css), to fill a card as tall as the graphs.
                      id = "hermes-day";
                      # Homepage shows four metrics a widget at most, so two widgets of three, one row each.
                      widgets =
                        map
                          (metrics: {
                            type = "prometheusmetric";
                            url = prometheus;
                            refreshInterval = 60000;
                            inherit metrics;
                          })
                          [
                            [
                              (metric "Turns"
                                ''sum(increase(gen_ai_agent_token_usage_count{gen_ai_token_type="output"}[24h])) or vector(0)''
                                count
                              )
                              (metric "Tokens"
                                "sum(increase(hermes_token_usage_total{token_type=~\"input|output\"}[24h])) or vector(0)"
                                {
                                  type = "number";
                                  options = {
                                    notation = "compact";
                                    maximumFractionDigits = 1;
                                  };
                                }
                              )
                              (metric "Model calls" "sum(increase(hermes_model_usage_total[24h])) or vector(0)" count)
                            ]
                            [
                              (metric "Approvals" "sum(increase(hermes_approval_count_total[24h])) or vector(0)" count)
                              (metric "Errors"
                                ''(sum(increase(hermes_api_error_count_total[24h])) or vector(0)) + (sum(increase(gen_ai_execute_tool_duration_seconds_count{error_type!=""}[24h])) or vector(0))''
                                count
                              )
                              (metric "Busy" "(sum(increase(hermes_active_time_seconds_total[24h])) or vector(0)) / 3600" {
                                type = "number";
                                options.maximumFractionDigits = 1;
                                suffix = " h";
                              })
                            ]
                          ];
                    }
                  ) entry
                ) (sited.Hermes or [ ])
                ++ hermesGraphs;
              Models = modelWork;
              Speed = modelGraphs;
              Health = [ health ];
              # Each with an id (problem-<name>) for homepage.css to hide while its list is empty.
              Problems =
                map
                  (lib.mapAttrs (
                    name: card: card // { id = "problem-${lib.toLower (lib.replaceStrings [ " " ] [ "-" ] name)}"; }
                  ))
                  [
                    alerts
                    failedUnits
                    sitesDown
                  ];
              Builds = buildStats;
              "Build activity" = buildGraphs;
              Network = [
                routerCard
                internet
                blocky
              ];
            };
          in
          lib.concatMap (name: lib.optional (all ? ${name}) { ${name} = all.${name}; }) tabGroups;
        bookmarks = [
          { Pinned = map pin pinned; }
          # Every site with a card, A to Z, wherever its card lives: one place to find any of them.
          {
            "Every site" =
              map
                (
                  name:
                  let
                    inherit (sites.${name}) homepage;
                  in
                  {
                    ${homepage.name} = [
                      {
                        inherit (homepage) icon description;
                        href = hrefOf name sites.${name};
                      }
                    ];
                  }
                )
                (
                  lib.sort (a: b: lib.toLower sites.${a}.homepage.name < lib.toLower sites.${b}.homepage.name) (
                    lib.attrNames (lib.filterAttrs (_: site: site.homepage != null) sites)
                  )
                );
          }
          {
            Cosmos = map link [
              [
                "Cosmos repo"
                "forgejo.png"
                "https://git.gatica.one/twins/Cosmos"
                "On Forgejo, where main lives"
              ]
              [
                "CI runs"
                "mdi-play-circle-outline"
                "https://git.gatica.one/twins/Cosmos/actions"
                "Every host built on each push"
              ]
              [
                "Pull requests"
                "mdi-source-pull"
                "https://git.gatica.one/twins/Cosmos/pulls"
                "Hermes' branches, waiting to merge"
              ]
              [
                "GitHub mirror"
                "si-github"
                "https://github.com/VerTwoStupidTwins/Cosmos"
                "Pushed from Forgejo"
              ]
              [
                "NetBird"
                "netbird.png"
                "https://app.netbird.io"
                "Peers, groups and policies"
              ]
              [
                "Spaceship"
                "mdi-dns"
                "https://www.spaceship.com/application/advanced-dns-application/manage/gatica.one"
                "gatica.one's DNS"
              ]
            ];
          }
          {
            Nix = map link [
              [
                "Packages"
                "nixos.png"
                "https://search.nixos.org/packages?channel=unstable"
                "search.nixos.org, unstable"
              ]
              [
                "Options"
                "nixos.png"
                "https://search.nixos.org/options?channel=unstable"
                "NixOS options, unstable"
              ]
              [
                "Home Manager"
                "mdi-home-outline"
                "https://home-manager-options.extranix.com"
                "Its options"
              ]
              [
                "Noogle"
                "mdi-function-variant"
                "https://noogle.dev"
                "Nix and lib functions"
              ]
              [
                "NixOS Wiki"
                "mdi-book-open-variant"
                "https://wiki.nixos.org"
                "How-tos and hardware notes"
              ]
              [
                "nix.dev"
                "mdi-school-outline"
                "https://nix.dev"
                "Tutorials and the Nix manual"
              ]
              [
                "PR tracker"
                "mdi-source-merge"
                "https://nixpk.gs/pr-tracker.html"
                "Which channels a nixpkgs PR has reached"
              ]
              [
                "Determinate"
                "mdi-snowflake"
                "https://docs.determinate.systems"
                "Determinate Nix's docs"
              ]
            ];
          }
          {
            Media = map link [
              [
                "TRaSH Guides"
                "mdi-book-cog-outline"
                "https://trash-guides.info"
                "Quality profiles Recyclarr follows"
              ]
              [
                "AniDB"
                "mdi-database-outline"
                "https://anidb.net"
                "Where Shoko matches anime"
              ]
              [
                "NZBgeek"
                "mdi-magnify"
                "https://nzbgeek.info"
                "The indexer"
              ]
              [
                "Newshosting"
                "mdi-server-network"
                "https://www.newshosting.com"
                "The Usenet provider"
              ]
            ];
          }
        ];
        widgets = [
          {
            datetime = {
              text_size = "xl";
              format = {
                dateStyle = "long";
                timeStyle = "short";
                hour12 = false;
              };
            };
          }
          # Where the owner lives stays out of this public repo: the place and its coordinates come from the
          # homepage-env secret, which Homepage substitutes for these placeholders. Open-Meteo, no key.
          {
            openmeteo = {
              label = "{{HOMEPAGE_VAR_WEATHER_LABEL}}";
              latitude = "{{HOMEPAGE_VAR_WEATHER_LATITUDE}}";
              longitude = "{{HOMEPAGE_VAR_WEATHER_LONGITUDE}}";
              timezone = "America/Los_Angeles";
              units = "imperial";
              # Minutes. Homepage caches a failed answer as long as a good one, so keep it short.
              cache = 5;
            };
          }
          {
            search = {
              provider = "duckduckgo";
              target = "_blank";
              showSearchSuggestions = true;
            };
          }
        ];
        customCSS = ''
          @import url("/theme.css");

          html.theme-slate, .theme-slate {
          ${
            lib.concatStrings (
              lib.mapAttrsToList (step: key: "  --color-${step}: var(--${key}-rgb, ${slate.${step}});\n") scale
            )
          }}

          ${builtins.readFile ./homepage.css}
          ${tagCSS}
        '';
        # The Gazette's headline above the tabs (gazette.nix).
        customJS = builtins.readFile ./homepage.js;
      };

      web.sites.home = {
        inherit port;
        healthPath = "/api/healthcheck";
        sso = true;
      };

      # The desktop's palette as CSS variables, put here by tenjin (modules/desktop/home-theme.nix) whenever the
      # wallpaper changes, and served to every browser. Reading it needs no sign-in (it's colours only); writing it
      # needs the theme token, checked in an include that sops renders at runtime, so the token never reaches the store.
      sops.secrets.chat-theme-token.sopsFile = ../../secrets/common.yaml;
      sops.templates."home-theme-auth.conf" = {
        owner = "nginx";
        content = ''
          if ($http_authorization != "Bearer ${config.sops.placeholder.chat-theme-token}") {
            set $theme_write "''${theme_write}-unauthorised";
          }
        '';
        restartUnits = [ "nginx.service" ];
      };
      systemd.tmpfiles.rules = [ "d ${themeDir} 0755 nginx nginx - -" ];
      systemd.services.nginx.serviceConfig.ReadWritePaths = [ themeDir ];
      services.nginx.virtualHosts."home.gatica.one".locations."= /theme.css".extraConfig = ''
        auth_request off;
        root ${themeDir};
        default_type text/css;
        add_header Cache-Control "no-cache" always;
        dav_methods PUT;
        client_max_body_size 16k;
        set $theme_write $request_method;
        include ${config.sops.templates."home-theme-auth.conf".path};
        # 403, not 401: the site turns a 401 into a redirect to the sign-in page, which curl would take as success.
        if ($theme_write = "PUT-unauthorised") {
          return 403;
        }
      '';

      # The host cards' icons, from the repo, behind the same sign-in as the page.
      services.nginx.virtualHosts."home.gatica.one".locations."^~ /host-icons/".extraConfig = ''
        alias ${icons}/;
        default_type image/svg+xml;
      '';

      # For the homelab map (modules/topology.nix).
      topology.self.services.homepage = {
        name = "Homepage";
        info = "home.gatica.one";
        details.role.text = "The start page: every site, the hosts and DNS at a glance.";
      };

      monitor = {
        units = [ "homepage-dashboard" ];
        ports.homepage = port;
      };
    };
}
