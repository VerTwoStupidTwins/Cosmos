# modules/features/observability/observed.nix
let
  # lugh collects everything (observability.nix).
  collector = "lugh.netbird.cloud";
in
{
  # What every watched host runs for lugh: Prometheus exporters for its system, disks and (on nabu) NVIDIA cards, and
  # Alloy sending its journal to Loki and its processes' CPU profiles to Pyroscope. NetBird's CosmosInfra →
  # CosmosWatched policy lets only lugh reach the exporters (modules/base/netbird.nix).
  flake.modules.nixos.observed =
    { config, lib, ... }:
    let
      cfg = config.observed;
      exporters = config.services.prometheus.exporters;
      ports = [
        exporters.node.port
        exporters.smartctl.port
      ]
      ++ lib.optional cfg.nvidia exporters.nvidia-gpu.port;
    in
    {
      options.observed.nvidia = lib.mkEnableOption "the NVIDIA GPU exporter, for hosts with NVIDIA cards";

      config = {
        # nginx's access log, one JSON object a request, to the journal and so through Alloy to Loki (identifier
        # nginx_access), where nothing read the file it wrote before (2026-12-16). The path without its query string,
        # which can carry sign-in codes and tokens. Replaces that file, which nothing rotated or read.
        services.nginx.commonHttpConfig = ''
          log_format cosmos_json escape=json '{"site":"$server_name","method":"$request_method","path":"$uri",'
            '"status":$status,"bytes":$body_bytes_sent,"seconds":$request_time,'
            '"upstream_status":"$upstream_status","upstream_seconds":"$upstream_response_time",'
            '"client":"$remote_addr","agent":"$http_user_agent"}';
          access_log syslog:server=unix:/dev/log,tag=nginx_access,severity=info,nohostname cosmos_json;
        '';

        services.prometheus.exporters = {
          node = {
            enable = true;
            # systemd: failed units for the alerts. hwmon (on by default) covers AMD and Intel GPU temperatures and power.
            enabledCollectors = [ "systemd" ];
          };
          smartctl.enable = true;
          nvidia-gpu.enable = cfg.nvidia;
        };

        networking.firewall.interfaces."nb-wt0".allowedTCPPorts = ports;

        services.alloy.enable = true;
        environment.etc."alloy/config.alloy".text = ''
          // The journal, by unit and level, to Loki on ${collector}. Alloy keeps its place in the journal, so a host
          // that was asleep or off the mesh sends what it missed when it's back, up to a day old.
          loki.relabel "journal" {
            forward_to = []

            rule {
              source_labels = ["__journal__systemd_unit"]
              target_label  = "unit"
            }
            rule {
              source_labels = ["__journal_priority_keyword"]
              target_label  = "level"
            }
            rule {
              source_labels = ["__journal_syslog_identifier"]
              target_label  = "identifier"
            }
          }

          loki.source.journal "journal" {
            max_age       = "24h"
            relabel_rules = loki.relabel.journal.rules
            labels        = { host = "${config.networking.hostName}" }
            forward_to    = [loki.write.lugh.receiver]
          }

          loki.write "lugh" {
            endpoint {
              url = "http://${collector}:3100/loki/api/v1/push"
            }
          }

          // CPU profiles of every process, sampled by eBPF, to Pyroscope on ${collector}: flame graphs per systemd unit
          // (or per program, for what runs outside one).
          discovery.process "all" {
            // The cgroup gives each process its systemd unit (off by default).
            discover_config {
              cgroup_path = true
            }
          }

          discovery.relabel "units" {
            targets = discovery.process.all.targets

            rule {
              source_labels = ["__meta_process_exe"]
              regex         = ".*/([^/]+)"
              target_label  = "service_name"
            }
            rule {
              source_labels = ["__meta_process_cgroup_path"]
              regex         = ".*/([^/]+)\\.service"
              target_label  = "service_name"
            }
            // The program too, for units that run several (llama-swap's llama-servers, whisper, tts).
            rule {
              source_labels = ["__meta_process_exe"]
              regex         = ".*/([^/]+)"
              target_label  = "exe"
            }
          }

          pyroscope.ebpf "cpu" {
            targets    = discovery.relabel.units.output
            forward_to = [pyroscope.write.lugh.receiver]
          }

          pyroscope.write "lugh" {
            endpoint {
              url = "http://${collector}:4040"
            }
            external_labels = { host = "${config.networking.hostName}" }
          }

          // Nix's OpenTelemetry traces (modules/base/determinate.nix), from the daemon and the CLI, to Tempo on
          // ${collector}. On loopback only, and on 4319 since lugh's Tempo holds 4318 there. Nix doesn't name the host
          // it ran on, so each trace gets host.name here. Every trace is kept (no sampling).
          otelcol.receiver.otlp "nix" {
            http {
              endpoint = "127.0.0.1:4319"
            }

            output {
              traces = [otelcol.processor.transform.host.input]
            }
          }

          otelcol.processor.transform "host" {
            error_mode = "ignore"

            trace_statements {
              context    = "resource"
              statements = [`set(attributes["host.name"], "${config.networking.hostName}")`]
            }

            output {
              traces = [otelcol.processor.batch.nix.input]
            }
          }

          otelcol.processor.batch "nix" {
            output {
              traces = [otelcol.exporter.otlphttp.lugh.input]
            }
          }

          otelcol.exporter.otlphttp "lugh" {
            client {
              endpoint = "http://${collector}:4318"
            }
          }
        '';

        # eBPF profiling needs root: loading BPF programs, perf events, and reading every process's memory maps.
        systemd.services.alloy.serviceConfig = {
          DynamicUser = lib.mkForce false;
          LimitMEMLOCK = "infinity";
        };

        monitor = {
          units = [
            "prometheus-node-exporter"
            "prometheus-smartctl-exporter"
            "alloy"
          ]
          ++ lib.optional cfg.nvidia "prometheus-nvidia-gpu-exporter";
          ports = {
            node-exporter = exporters.node.port;
            smartctl-exporter = exporters.smartctl.port;
          }
          // lib.optionalAttrs cfg.nvidia { nvidia-gpu-exporter = exporters.nvidia-gpu.port; };
        };
      };
    };
}
