# modules/features/observability/observability.nix
{ config, lib, ... }:
let
  ports = config.cosmos.observabilityPorts;
  hosts = lib.filterAttrs (_: host: host.monitoring != "off") config.cosmos.inventory;
  hostNames = builtins.attrNames hosts;
  sometimesOff = builtins.filter (h: hosts.${h}.monitoring == "intermittent") hostNames;
  servers = builtins.filter (h: hosts.${h}.monitoring == "always") hostNames;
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

      hostSecrets = ../../../secrets/${config.networking.hostName}.yaml;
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
        # timings, hermes/plugins.nix).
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
              builtins.filter (h: hosts.${h}.nvidia) hostNames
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
          (probe "http_2xx" (lib.mapAttrsToList (_: site: site.healthUrl) config.web.sites))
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

      web.sites.grafana = {
        monitoredUnits = [ "grafana" ];
        listener = "grafana";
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
        monitoredUnits = [ "prometheus" ];
        listener = "prometheus";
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
        monitoredUnits = [ "alertmanager" ];
        listener = "alertmanager";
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
          "alertmanager-ntfy"
          "prometheus-blackbox-exporter"
          "loki"
          "tempo"
        ];
        ports = {
          inherit (ports)
            loki
            tempo
            ;
          alertmanager-ntfy = ports.alertmanagerNtfy;
          blackbox = ports.blackbox;
        };
      };
    };
}
