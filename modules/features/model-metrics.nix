# modules/features/model-metrics.nix
{
  # nabu's models in Prometheus and Grafana, on lugh: llama-metrics on each model host (modules/llm/swap.nix) serves
  # the loaded llama-servers' counters (tokens read and written, time spent, requests in flight) with a model label, plus
  # which models are loaded, and passes on llama-swap's peers' own (Radiance, which runs main, names them as vLLM does).
  # A model that isn't loaded has no counters; a reload starts them from zero again, which rate() and increase() take
  # in their stride. The Models dashboard shows them, and the Gazette counts the day's tokens.
  #
  # Each query asks both namings, joined by `or`: a model is in one server or the other, never both. Tokens read are
  # only those the server had to read, not those it resumed from its cache: llama.cpp's prompt_tokens_total, and
  # Radiance's prefill_tokens_total (its vllm:prompt_tokens_total counts cached tokens too: a repeated 16.8K prompt
  # added 16.8K to it and 459 to prefill, 2026-12-15).
  flake.modules.nixos.model-metrics =
    { lib, pkgs, ... }:
    let
      # The hosts that run llama-swap (llm.models), and the port llama-metrics listens on there.
      modelHosts = [ "nabu" ];
      port = 9152;

      # Tokens written and read by each model, whichever server it runs in.
      written =
        fn: window:
        "sum by (model) (${fn}(llamacpp:tokens_predicted_total[${window}])) or sum by (model) (${fn}(vllm:generation_tokens_total[${window}]))";
      read =
        fn: window:
        "sum by (model) (${fn}(llamacpp:prompt_tokens_total[${window}])) or sum by (model) (${fn}(radiance:prefill_tokens_total[${window}]))";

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
                expr = "${written "rate" "5m"}";
                legendFormat = "{{model}}";
              }
            ] { fieldConfig.defaults.unit = "short"; })
            (panel 3 "Tokens read per second (prompts)" "timeseries" (pos 12 6 12 8) [
              {
                expr = "${read "rate" "5m"}";
                legendFormat = "{{model}}";
              }
            ] { fieldConfig.defaults.unit = "short"; })
            (panel 4 "Generation speed while writing" "timeseries" (pos 0 14 12 8)
              [
                {
                  expr = "(sum by (model) (rate(llamacpp:tokens_predicted_total[5m])) / sum by (model) (rate(llamacpp:tokens_predicted_seconds_total[5m]))) or (sum by (model) (rate(vllm:generation_tokens_total[5m])) / sum by (model) (rate(vllm:request_decode_time_seconds_sum[5m])))";
                  legendFormat = "{{model}}";
                }
              ]
              {
                fieldConfig.defaults.unit = "short";
                description = "Tokens per second of actual generation for one request, not counting idle time. Several requests at once on main each write a little slower, together faster.";
              }
            )
            (panel 5 "Requests in flight" "timeseries" (pos 12 14 12 8) [
              {
                expr = "sum by (model) (llamacpp:requests_processing) or sum by (model) (vllm:num_requests_running)";
                legendFormat = "{{model}} working";
              }
              {
                expr = "sum by (model) (llamacpp:requests_deferred) or sum by (model) (vllm:num_requests_waiting)";
                legendFormat = "{{model}} waiting";
              }
            ] { fieldConfig.defaults.custom.drawStyle = "bars"; })
            (panel 6 "Tokens in the last 24 hours" "bargauge" (pos 0 22 24 7)
              [
                {
                  expr = "${written "increase" "24h"}";
                  legendFormat = "{{model}} written";
                }
                {
                  expr = "${read "increase" "24h"}";
                  legendFormat = "{{model}} read";
                }
              ]
              {
                fieldConfig.defaults.unit = "short";
                options.displayMode = "gradient";
              }
            )
            # Radiance's own: the two things its tuning turned on, which a bad config or an upgrade could quietly lose.
            (panel 7 "Prompt resumed from cache (Radiance)" "timeseries" (pos 0 29 12 8)
              [
                {
                  expr = "sum by (model) (rate(vllm:prefix_cache_hits_total[1h])) / sum by (model) (rate(vllm:prefix_cache_queries_total[1h]))";
                  legendFormat = "{{model}}";
                }
              ]
              {
                description = "Share of prompt tokens main resumed from its cache rather than read, over the last hour. A conversation's later turns should mostly come from the cache; near zero during chats means the recurrent-layer checkpoints are off (modules/hosts/nabu/llm.nix).";
                fieldConfig.defaults = {
                  unit = "percentunit";
                  min = 0;
                  max = 1;
                };
              }
            )
            (panel 8 "Drafted tokens accepted (Radiance)" "timeseries" (pos 12 29 12 8)
              [
                {
                  expr = "sum by (model, position) (rate(radiance:draft_position_accepted_total[1h])) / sum by (model, position) (rate(radiance:draft_position_reached_total[1h]))";
                  legendFormat = "{{model}} token {{position}}";
                }
              ]
              {
                description = "How often each token the MTP head drafts ahead is kept (position 0 is the first), over the last hour. About 0.9 and 0.6 when tuned; much lower and drafting costs more than it saves.";
                fieldConfig.defaults = {
                  unit = "percentunit";
                  min = 0;
                  max = 1;
                };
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
