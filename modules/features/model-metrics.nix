# modules/features/model-metrics.nix
{
  # nabu's models in Prometheus and Grafana, on lugh: llama-metrics on each model host (modules/llm/swap.nix) serves
  # the loaded llama-servers' counters (tokens read and written, time spent, requests in flight) with a model label, plus
  # which models are loaded. A model that isn't loaded has no counters; a reload starts them from zero again, which
  # rate() and increase() take in their stride. The Models dashboard shows them, and the Gazette counts the day's
  # tokens.
  flake.modules.nixos.model-metrics =
    { lib, pkgs, ... }:
    let
      # The hosts that run llama-swap (llm.models), and the port llama-metrics listens on there.
      modelHosts = [ "nabu" ];
      port = 9152;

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
      dashboard = pkgs.writeText "models.json" (
        builtins.toJSON {
          title = "Models";
          uid = "models";
          tags = [ "homelab" ];
          time = {
            from = "now-24h";
            to = "now";
          };
          refresh = "1m";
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
            (panel 1 "Loaded" "state-timeline" (pos 0 0 24 6)
              [
                {
                  expr = "max by (model) (llamaswap_model_loaded)";
                  legendFormat = "{{model}}";
                }
              ]
              {
                options = {
                  showValue = "never";
                  mergeValues = true;
                };
              }
            )
            (panel 2 "Tokens written per second" "timeseries" (pos 0 6 12 8) [
              {
                expr = "sum by (model) (rate(llamacpp:tokens_predicted_total[5m]))";
                legendFormat = "{{model}}";
              }
            ] { fieldConfig.defaults.unit = "short"; })
            (panel 3 "Tokens read per second (prompts)" "timeseries" (pos 12 6 12 8) [
              {
                expr = "sum by (model) (rate(llamacpp:prompt_tokens_total[5m]))";
                legendFormat = "{{model}}";
              }
            ] { fieldConfig.defaults.unit = "short"; })
            (panel 4 "Generation speed while writing" "timeseries" (pos 0 14 12 8)
              [
                {
                  expr = "sum by (model) (rate(llamacpp:tokens_predicted_total[5m])) / sum by (model) (rate(llamacpp:tokens_predicted_seconds_total[5m]))";
                  legendFormat = "{{model}}";
                }
              ]
              {
                fieldConfig.defaults.unit = "short";
                description = "Tokens per second of actual generation, not counting idle time.";
              }
            )
            (panel 5 "Requests in flight" "timeseries" (pos 12 14 12 8) [
              {
                expr = "sum by (model) (llamacpp:requests_processing)";
                legendFormat = "{{model}} working";
              }
              {
                expr = "sum by (model) (llamacpp:requests_deferred)";
                legendFormat = "{{model}} waiting";
              }
            ] { fieldConfig.defaults.custom.drawStyle = "bars"; })
            (panel 6 "Tokens in the last 24 hours" "bargauge" (pos 0 22 24 7)
              [
                {
                  expr = "sum by (model) (increase(llamacpp:tokens_predicted_total[24h]))";
                  legendFormat = "{{model}} written";
                }
                {
                  expr = "sum by (model) (increase(llamacpp:prompt_tokens_total[24h]))";
                  legendFormat = "{{model}} read";
                }
              ]
              {
                fieldConfig.defaults.unit = "short";
                options.displayMode = "gradient";
              }
            )
          ];
        }
      );
    in
    {
      services.prometheus.scrapeConfigs = [
        {
          job_name = "llama";
          static_configs = map (host: {
            targets = [ "${host}.netbird.cloud:${toString port}" ];
            labels.host = host;
          }) modelHosts;
        }
      ];

      observability.dashboards = [
        {
          name = "models.json";
          path = dashboard;
        }
      ];
    };
}
