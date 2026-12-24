# modules/features/observability/telemetry.nix
{ config, ... }:
let
  ports = config.cosmos.observabilityPorts;
in
{
  flake.modules.nixos.observability = { config, ... }: {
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

    # Traces: each turn of an agent as one tree of model calls, tools, approvals and subagents (Hermes, hermes/plugins.nix),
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
  };
}
