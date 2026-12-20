# modules/features/observability.nix
let
  # The watched hosts (each imports nixos.observed). The desktops are often off, asleep or away, so they get no down
  # alerts and no ping probes.
  hosts = {
    lugh = { };
    nabu.nvidia = true;
    kuebiko.nvidia = true;
    nisaba = { };
    tenjin.sometimesOff = true;
    brigid.sometimesOff = true;
    odin.sometimesOff = true;
  };
  hostNames = builtins.attrNames hosts;
  sometimesOff = builtins.filter (h: hosts.${h}.sometimesOff or false) hostNames;
  servers = builtins.filter (h: !(hosts.${h}.sometimesOff or false)) hostNames;
in
{
  # The homelab's watchtower, on lugh: Prometheus scrapes every host's exporters, Loki keeps their journals, Grafana
  # shows both at grafana.gatica.one, and Alertmanager pushes what needs attention to the phone through ntfy.
  flake.modules.nixos.observability =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      ports = {
        prometheus = 9090;
        alertmanager = 9093;
        alertmanagerNtfy = 8000;
        blackbox = 9115;
        loki = 3100;
        pyroscope = 4040;
        grafana = 3000;
        tempo = 3200;
        # Tempo's own gRPC port (its default, 9095, is taken on lugh) and its OTLP/HTTP receiver.
        tempoGrpc = 9097;
        tempoOtlp = 4318;
      };

      alwaysOn = ''host!~"${lib.concatStringsSep "|" sometimesOff}"'';

      target = host: port: {
        targets = [ "${host}.netbird.cloud:${toString port}" ];
        labels.host = host;
      };
      exporter = config.services.prometheus.exporters;

      rule = name: expr: for: severity: summary: {
        alert = name;
        inherit expr for;
        labels = { inherit severity; };
        annotations.summary = summary;
      };
      # For readings that hover around their threshold (temperatures): once firing, it stays so until 15 minutes
      # under it, instead of firing and resolving (one phone push each) every few minutes.
      held = r: r // { keep_firing_for = "15m"; };

      # Temperatures by the chip that reports them, from node_hwmon_chip_names.
      hwmonTempOf =
        sensors: chips:
        ''node_hwmon_temp_celsius{sensor=~"${sensors}"} * on(instance, chip) group_left(chip_name) node_hwmon_chip_names{chip_name=~"${chips}"}'';
      hwmonTemp = hwmonTempOf ".*";
      realFilesystems = ''fstype!~"tmpfs|devtmpfs|ramfs|squashfs|overlay|fuse.*|nsfs|efivarfs"'';
      # bcachefs mounts each subvolume of one filesystem separately; one alert per device is enough.
      diskUsed = "max by (host, device) (100 * (1 - node_filesystem_avail_bytes{${realFilesystems}} / node_filesystem_size_bytes{${realFilesystems}}))";

      rules = pkgs.writeText "homelab-rules.yml" (
        builtins.toJSON {
          groups = [
            {
              name = "hosts";
              rules = [
                (rule "HostDown" ''up{job="node", ${alwaysOn}} == 0'' "5m" "critical"
                  "{{ $labels.host }} isn't answering"
                )
                (rule "ExporterDown" ''up{job!="node", ${alwaysOn}} == 0'' "10m" "warning"
                  "{{ $labels.job }} on {{ $labels.host }} isn't answering"
                )
                # Not tzupdate: it fails whenever a laptop wakes before its network, and tries again within the hour.
                (rule "SystemdUnitFailed" ''node_systemd_unit_state{state="failed", name!="tzupdate.service"} == 1''
                  "2m"
                  "warning"
                  "{{ $labels.name }} failed on {{ $labels.host }}"
                )
                (rule "MemoryLow" "node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes < 0.10" "10m"
                  "warning"
                  "{{ $labels.host }} has under 10% of its RAM available"
                )
                (rule "DiskFilling" "${diskUsed} > 85" "15m" "warning"
                  "{{ $labels.device }} on {{ $labels.host }} is {{ $value | printf \"%.0f\" }}% full"
                )
                (rule "DiskFull" "${diskUsed} > 95" "5m" "critical"
                  "{{ $labels.device }} on {{ $labels.host }} is {{ $value | printf \"%.0f\" }}% full"
                )
                # One per host, from the package reading (temp1: k10temp's Tctl, coretemp's package), not one per
                # sensor (lugh's 5900X has three). 90 °C is the 5900X's limit; it peaks there under builds.
                (held (
                  rule "CpuHot" "max by (host) (${hwmonTempOf "temp1" "k10temp|coretemp"}) > 90" "10m" "warning"
                    "The CPU on {{ $labels.host }} is at {{ $value }} °C"
                ))
              ];
            }
            {
              name = "disks";
              rules = [
                (rule "SmartFailing" "smartctl_device_smart_status == 0" "0m" "critical"
                  "{{ $labels.device }} on {{ $labels.host }} reports SMART failure"
                )
                (rule "NvmeCriticalWarning" "smartctl_device_critical_warning > 0" "0m" "critical"
                  "{{ $labels.device }} on {{ $labels.host }} raised an NVMe critical warning"
                )
                (rule "NvmeWorn" "smartctl_device_percentage_used > 80" "1h" "warning"
                  "{{ $labels.device }} on {{ $labels.host }} has used {{ $value }}% of its rated life"
                )
                (held (
                  rule "NvmeHot" ''smartctl_device_temperature{temperature_type="current"} > 70'' "10m" "warning"
                    "{{ $labels.device }} on {{ $labels.host }} is at {{ $value }} °C"
                ))
              ];
            }
            {
              name = "gpus";
              rules = [
                # The P100s slow down at 82 °C and shut down at 85; nabu's fan holds them near 70.
                (held (
                  rule "NvidiaGpuHot" "nvidia_smi_temperature_gpu > 80" "2m" "critical"
                    "{{ $labels.name }} on {{ $labels.host }} is at {{ $value }} °C"
                ))
                (held (
                  rule "GpuHot" "${hwmonTemp "amdgpu|xe"} > 90" "5m" "warning"
                    "A {{ $labels.chip_name }} card on {{ $labels.host }} is at {{ $value }} °C"
                ))
              ];
            }
            {
              name = "probes";
              rules = [
                (rule "ProbeFailed" "probe_success == 0" "5m" "critical" "{{ $labels.instance }} isn't answering")
                (rule "CertExpiring" "probe_ssl_earliest_cert_expiry - time() < 14 * 86400" "1h" "warning"
                  "The certificate for {{ $labels.instance }} expires in under two weeks"
                )
              ];
            }
          ];
        }
      );

      blackboxConfig = pkgs.writeText "blackbox.yml" (
        builtins.toJSON {
          modules = {
            http_2xx = {
              prober = "http";
              http.preferred_ip_protocol = "ip4";
            };
            icmp = {
              prober = "icmp";
              icmp.preferred_ip_protocol = "ip4";
            };
            # A DNS server that answers grafana.gatica.one with an address (dns.nix).
            dns_gatica = {
              prober = "dns";
              dns = {
                query_name = "grafana.gatica.one";
                query_type = "A";
                preferred_ip_protocol = "ip4";
                valid_rcodes = [ "NOERROR" ];
                validate_answer_rrs.fail_if_none_matches_regexp = [ ".*\\sA\\s.*" ];
              };
            };
          };
        }
      );

      # Probes go through the blackbox exporter, which gets the target as a parameter.
      probe = module: targets: {
        job_name = "probe-${module}";
        metrics_path = "/probe";
        params.module = [ module ];
        static_configs = [ { inherit targets; } ];
        relabel_configs = [
          {
            source_labels = [ "__address__" ];
            target_label = "__param_target";
          }
          {
            source_labels = [ "__param_target" ];
            target_label = "instance";
          }
          {
            target_label = "__address__";
            replacement = "127.0.0.1:${toString ports.blackbox}";
          }
        ];
      };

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
      hostSecrets = ../../secrets/${config.networking.hostName}.yaml;
    in
    {
      # What other modules can add to the watchtower.
      imports = [
        {
          options.observability = {
            dashboards = lib.mkOption {
              type = lib.types.listOf lib.types.attrs;
              default = [ ];
              description = "More Grafana dashboards, as linkFarm entries ({ name = \"x.json\"; path = …; }).";
            };
            dnsProbeTargets = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "DNS servers (host:port) that must answer grafana.gatica.one.";
            };
          };
        }
      ];

      services.prometheus = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = ports.prometheus;
        # Its own links, and the source link on each alert, point here (prometheus.gatica.one, behind Pocket ID).
        webExternalUrl = "https://prometheus.gatica.one";
        retentionTime = "90d";
        # Also takes metrics pushed over OTLP at /api/v1/otlp/v1/metrics, on loopback only (Hermes' tokens, costs and
        # timings, hermes.nix).
        extraFlags = [ "--web.enable-otlp-receiver" ];
        globalConfig.scrape_interval = "30s";
        ruleFiles = [ rules ];
        alertmanagers = [
          { static_configs = [ { targets = [ "127.0.0.1:${toString ports.alertmanager}" ]; } ]; }
        ];
        scrapeConfigs = [
          {
            job_name = "node";
            static_configs = map (h: target h exporter.node.port) hostNames;
          }
          {
            job_name = "smartctl";
            static_configs = map (h: target h exporter.smartctl.port) hostNames;
          }
          {
            job_name = "nvidia-gpu";
            static_configs = map (h: target h exporter.nvidia-gpu.port) (
              builtins.filter (h: hosts.${h}.nvidia or false) hostNames
            );
          }
          {
            job_name = "loki";
            static_configs = [
              {
                targets = [ "127.0.0.1:${toString ports.loki}" ];
                labels.host = config.networking.hostName;
              }
            ];
          }
          # Every site behind the web gateway, at its health path: a site that stops answering, or whose
          # certificate is about to run out, raises an alert without being listed here.
          (probe "http_2xx" (
            lib.mapAttrsToList (name: site: "https://${name}.gatica.one${site.healthPath}") config.web.sites
          ))
          (probe "icmp" (map (h: "${h}.netbird.cloud") servers))
          (probe "dns_gatica" config.observability.dnsProbeTargets)
        ];

        alertmanager = {
          enable = true;
          listenAddress = "127.0.0.1";
          port = ports.alertmanager;
          webExternalUrl = "https://alertmanager.gatica.one";
          configuration = {
            route = {
              receiver = "homelab";
              group_by = [
                "alertname"
                "host"
              ];
              group_wait = "30s";
              group_interval = "5m";
              repeat_interval = "4h";
            };
            receivers = [
              {
                name = "homelab";
                webhook_configs = [
                  { url = "http://127.0.0.1:${toString ports.alertmanagerNtfy}/hook"; }
                ];
              }
            ];
          };
        };

        # Alertmanager's webhooks become ntfy messages. It talks to ntfy directly, not through nginx, so alerts don't
        # depend on DNS or the certificate.
        alertmanager-ntfy = {
          enable = true;
          settings = {
            http.addr = "127.0.0.1:${toString ports.alertmanagerNtfy}";
            ntfy = {
              baseurl = "http://127.0.0.1:${toString config.web.sites.ntfy.port}";
              notification = {
                topic = "homelab";
                # On the phone: critical rings through (urgent), a warning is an ordinary notification, and
                # "Resolved" lands quietly in the list (low: no sound or vibration).
                priority = ''status == "resolved" ? "low" : (labels.severity == "critical" ? "urgent" : "default")'';
              };
            };
          };
          extraConfigFiles = [ config.sops.templates."alertmanager-ntfy.yml".path ];
        };

        exporters.blackbox = {
          enable = true;
          listenAddress = "127.0.0.1";
          port = ports.blackbox;
          configFile = blackboxConfig;
        };
      };

      sops.secrets.ntfy-alertmanager-token.sopsFile = hostSecrets;
      sops.templates."alertmanager-ntfy.yml".content = builtins.toJSON {
        ntfy.auth.token = config.sops.placeholder.ntfy-alertmanager-token;
      };

      services.loki = {
        enable = true;
        configuration = {
          auth_enabled = false;
          server = {
            http_listen_port = ports.loki;
            grpc_listen_port = 9096;
          };
          frontend.address = "127.0.0.1";
          common = {
            path_prefix = config.services.loki.dataDir;
            storage.filesystem = {
              chunks_directory = "${config.services.loki.dataDir}/chunks";
              rules_directory = "${config.services.loki.dataDir}/rules";
            };
            replication_factor = 1;
            # Every component on loopback. Left to itself, the query frontend advertises the LAN address it found at
            # start, and its querier dials that: after lugh moved from .6 to .22, every log query hung until Grafana
            # gave up with a 502 (2026-12-16), while ingestion went on.
            instance_addr = "127.0.0.1";
            ring = {
              instance_addr = "127.0.0.1";
              kvstore.store = "inmemory";
            };
          };
          schema_config.configs = [
            {
              from = "2026-11-01";
              store = "tsdb";
              object_store = "filesystem";
              schema = "v13";
              index = {
                prefix = "index_";
                period = "24h";
              };
            }
          ];
          limits_config = {
            retention_period = "720h";
            # A laptop back from a few days away still gets its logs in.
            reject_old_samples_max_age = "168h";
          };
          compactor = {
            working_directory = "${config.services.loki.dataDir}/compactor";
            retention_enabled = true;
            delete_request_store = "filesystem";
          };
          analytics.reporting_enabled = false;
        };
      };
      # Every watched host's Alloy pushes here, through NetBird's CosmosWatched → CosmosInfra policy (modules/base/netbird.nix).
      # Continuous CPU profiles: every watched host's Alloy profiles its processes by eBPF and pushes here
      # (observed.nix); Grafana shows them as flame graphs (Explore, or Drilldown → Profiles). The simpler v1 storage
      # on the local disk, kept 30 days; no usage reports to Grafana Labs.
      services.pyroscope = {
        enable = true;
        settings.server = {
          http_listen_address = "0.0.0.0";
          http_listen_port = ports.pyroscope;
        };
        extraFlags = [
          "-architecture.storage=v1"
          # v1 writes through the ingester and is read back without the v2 query backend.
          "-write-path=ingester"
          "-enable-query-backend=false"
          # One instance: no one to wait for before taking profiles.
          "-ingester.min-ready-duration=0"
          "-compactor.blocks-retention-period=720h"
          "-usage-stats.enabled=false"
        ];
      };

      # Traces: each turn of an agent as one tree of model calls, tools, approvals and subagents (Hermes, hermes.nix),
      # pushed over OTLP/HTTP on loopback, and every host's Nix commands, builds and substitutions, through its Alloy. Grafana shows them (Explore → Tempo). Single binary on the local disk, kept 30
      # days; no usage reports to Grafana Labs.
      services.tempo = {
        enable = true;
        settings =
          let
            dir = "/var/lib/tempo";
          in
          {
            stream_over_http_enabled = true;
            server = {
              http_listen_address = "127.0.0.1";
              http_listen_port = ports.tempo;
              grpc_listen_address = "127.0.0.1";
              grpc_listen_port = ports.tempoGrpc;
            };
            distributor = {
              # The default 2 KB would cut prompts and replies mid-way.
              max_attribute_bytes = 131072;
              # Every address: Hermes posts on loopback, every watched host's Alloy over NetBird (Nix's traces,
              # observed.nix). The firewall opens it on nb-wt0 only, as for Loki and Pyroscope.
              receivers.otlp.protocols.http.endpoint = "0.0.0.0:${toString ports.tempoOtlp}";
            };
            storage.trace = {
              backend = "local";
              wal.path = "${dir}/wal";
              local.path = "${dir}/blocks";
            };
            # Tempo 3 keeps these under /var/tempo unless told otherwise.
            live_store = {
              shutdown_marker_dir = "${dir}/live-store/shutdown-marker";
              wal.path = "${dir}/live-store/traces";
            };
            backend_scheduler.local_work_path = "${dir}/work";
            backend_worker.compaction.block_retention = "720h";
            usage_report.reporting_enabled = false;
          };
      };

      networking.firewall.interfaces."nb-wt0".allowedTCPPorts = [
        ports.loki
        ports.pyroscope
        ports.tempoOtlp
      ];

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

      web.sites.grafana = {
        healthPath = "/api/health";
        port = ports.grafana;
        websockets = true;
        homepage = {
          name = "Grafana";
          group = "Tools";
          icon = "grafana.png";
          description = "Dashboards: hosts, GPUs, DNS, logs";
        };
      };

      # Their own pages, for queries and for silencing alerts from tenjin; neither has a sign-in of its own.
      web.sites.prometheus = {
        port = ports.prometheus;
        healthPath = "/-/healthy";
        sso = true;
        homepage = {
          name = "Prometheus";
          group = "Tools";
          icon = "prometheus.png";
          description = "Metrics, targets and alert rules";
        };
      };
      web.sites.alertmanager = {
        port = ports.alertmanager;
        healthPath = "/-/healthy";
        sso = true;
        homepage = {
          name = "Alertmanager";
          group = "Tools";
          icon = "alertmanager.png";
          description = "Firing alerts and silences";
        };
      };

      monitor = {
        units = [
          "prometheus"
          "alertmanager"
          "alertmanager-ntfy"
          "prometheus-blackbox-exporter"
          "loki"
          "grafana"
          "tempo"
        ];
        ports = {
          inherit (ports)
            prometheus
            alertmanager
            loki
            grafana
            tempo
            ;
          alertmanager-ntfy = ports.alertmanagerNtfy;
          blackbox = ports.blackbox;
        };
      };
    };
}
