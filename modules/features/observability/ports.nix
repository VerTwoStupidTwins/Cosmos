# modules/features/observability/ports.nix
# Scrapers and Grafana data sources must use the same listener ports.
{ lib, ... }:
{
  options.cosmos.observabilityPorts = lib.mkOption {
    type = lib.types.attrsOf lib.types.port;
    default = {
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
  };
}
