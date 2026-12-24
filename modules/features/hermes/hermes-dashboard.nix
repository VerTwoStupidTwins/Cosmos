# modules/features/hermes/hermes-dashboard.nix
{
  # The Hermes dashboard in Grafana, on lugh: what the agent did and how long it took, from hermes_otel's metrics in
  # Prometheus (hermes/plugins.nix) and its turns in Tempo (observability.nix). Counters that haven't happened yet (approvals,
  # errors, subagents, cost) show as empty or zero until the first one.
  flake.modules.nixos.hermes-dashboard =
    { lib, pkgs, ... }:
    let
      prometheus = {
        type = "prometheus";
        uid = "\${datasource}";
      };
      tempo = {
        type = "tempo";
        uid = "tempo";
      };
      panel =
        id: title: type: gridPos: targets: extra:
        {
          inherit
            id
            title
            type
            gridPos
            ;
          datasource = prometheus;
          targets = lib.imap0 (
            i: t:
            {
              datasource = prometheus;
              refId = builtins.elemAt [ "A" "B" "C" "D" ] i;
            }
            // t
          ) targets;
        }
        // extra;
      row = id: title: y: {
        inherit id title;
        type = "row";
        collapsed = false;
        gridPos = pos 0 y 24 1;
        panels = [ ];
      };
      pos = x: y: w: h: {
        inherit
          x
          y
          w
          h
          ;
      };

      # One number for the dashboard's time range.
      stat =
        id: title: x: expr: description:
        panel id title "stat" (pos x 0 4 4) [ { inherit expr; } ] {
          inherit description;
          fieldConfig.defaults = {
            unit = "short";
            decimals = 0;
          };
          options = {
            reduceOptions.calcs = [ "lastNotNull" ];
            graphMode = "none";
            colorMode = "none";
          };
        };
      # The median and the slowest twentieth of a histogram, by one label.
      quantiles = metric: by: [
        {
          expr = "histogram_quantile(0.5, sum by (le, ${by}) (rate(${metric}_bucket[$__rate_interval])))";
          legendFormat = "{{${by}}} median";
        }
        {
          expr = "histogram_quantile(0.95, sum by (le, ${by}) (rate(${metric}_bucket[$__rate_interval])))";
          legendFormat = "{{${by}}} p95";
        }
      ];
      seconds = {
        fieldConfig.defaults.unit = "s";
      };
      bars = {
        fieldConfig.defaults = {
          unit = "short";
          custom = {
            drawStyle = "bars";
            stacking.mode = "normal";
          };
        };
      };
      bargauge = {
        fieldConfig.defaults.unit = "short";
        options = {
          displayMode = "gradient";
          orientation = "horizontal";
        };
      };

      dashboard = pkgs.writeText "hermes.json" (
        builtins.toJSON {
          title = "Hermes";
          uid = "hermes";
          tags = [ "homelab" ];
          time = {
            from = "now-24h";
            to = "now";
          };
          refresh = "1m";
          schemaVersion = 39;
          links = [
            {
              title = "Models";
              type = "link";
              url = "/d/models";
            }
          ];
          templating.list = [
            {
              name = "datasource";
              type = "datasource";
              query = "prometheus";
              label = "Data source";
            }
          ];
          panels = [
            (stat 1 "Turns" 0
              ''sum(increase(gen_ai_agent_token_usage_count{gen_ai_token_type="output"}[$__range]))''
              "Messages Hermes answered, each with however many model calls and tools it took."
            )
            (stat 2 "Model calls" 4 "sum(increase(hermes_model_usage_total[$__range]))"
              "Every request to a model: the conversation's own, subagents' and background jobs'."
            )
            (stat 3 "Tokens" 8 "sum(increase(hermes_token_usage_total[$__range]))"
              "Read and written, every model together."
            )
            (stat 4 "Tool calls" 12 "sum(increase(gen_ai_execute_tool_duration_seconds_count[$__range]))" "")
            (stat 5 "Approvals asked" 16 "sum(increase(hermes_approval_count_total[$__range])) or vector(0)"
              "Times Hermes waited for a decision on something it wanted to run, by you or the decision model."
            )
            (stat 6 "Errors" 20
              ''(sum(increase(hermes_api_error_count_total[$__range])) or vector(0)) + (sum(increase(gen_ai_execute_tool_duration_seconds_count{error_type!=""}[$__range])) or vector(0))''
              "Failed model requests and failed tool calls."
            )

            (row 7 "Models" 4)
            (panel 8 "Tokens per minute" "timeseries" (pos 0 5 12 8) [
              {
                expr = "sum by (model, token_type) (rate(hermes_token_usage_total[$__rate_interval])) * 60";
                legendFormat = "{{model}} {{token_type}}";
              }
            ] { fieldConfig.defaults.unit = "short"; })
            (panel 9 "Model calls, by who made them" "timeseries" (pos 12 5 12 8) [
              {
                expr = "sum by (model, query_source) (increase(hermes_model_usage_total[$__rate_interval]))";
                legendFormat = "{{model}} ({{query_source}})";
              }
            ] bars)
            (panel 10 "Model call time" "timeseries" (pos 0 13 12 8)
              (quantiles "gen_ai_client_operation_duration_seconds" "gen_ai_request_model")
              (
                seconds
                // {
                  description = "From sending the request to the last token, retries included.";
                }
              )
            )
            (panel 11 "Time to first token" "timeseries" (pos 12 13 12 8)
              (quantiles "hermes_api_time_to_first_chunk_seconds" "model")
              (
                seconds
                // {
                  description = "How long a streamed reply takes to start: reading the prompt, and loading the model if llama-swap had to.";
                }
              )
            )
            (panel 12 "Tokens per turn" "timeseries" (pos 0 21 12 8) [
              {
                expr = "sum by (gen_ai_token_type) (rate(gen_ai_agent_token_usage_sum[$__rate_interval])) / sum by (gen_ai_token_type) (rate(gen_ai_agent_token_usage_count[$__rate_interval]))";
                legendFormat = "{{gen_ai_token_type}}";
              }
            ] { fieldConfig.defaults.unit = "short"; })
            (panel 13 "Prompt read from cache" "timeseries" (pos 12 21 12 8)
              [
                {
                  expr = ''sum by (model) (rate(hermes_prompt_cache_tokens_total{cache_result="hit"}[$__rate_interval])) / sum by (model) (rate(hermes_prompt_cache_tokens_total[$__rate_interval]))'';
                  legendFormat = "{{model}}";
                }
              ]
              {
                description = "The share of prompt tokens the model server already had, so didn't have to read again.";
                fieldConfig.defaults = {
                  unit = "percentunit";
                  min = 0;
                  max = 1;
                };
              }
            )

            (row 14 "Tools" 29)
            (panel 15 "Tool calls" "bargauge" (pos 0 30 8 9) [
              {
                expr = "sort_desc(sum by (gen_ai_tool_name) (increase(gen_ai_execute_tool_duration_seconds_count[$__range])))";
                legendFormat = "{{gen_ai_tool_name}}";
                instant = true;
              }
            ] bargauge)
            (panel 16 "Slowest tool calls (p95)" "timeseries" (pos 8 30 8 9) [
              {
                expr = "histogram_quantile(0.95, sum by (le, gen_ai_tool_name) (rate(gen_ai_execute_tool_duration_seconds_bucket[$__rate_interval])))";
                legendFormat = "{{gen_ai_tool_name}}";
              }
            ] seconds)
            (panel 17 "Failed tool calls" "timeseries" (pos 16 30 8 9) [
              {
                expr = ''sum by (gen_ai_tool_name, error_type) (increase(gen_ai_execute_tool_duration_seconds_count{error_type!=""}[$__rate_interval]))'';
                legendFormat = "{{gen_ai_tool_name}}: {{error_type}}";
              }
            ] bars)

            (row 18 "You and Hermes" 39)
            (panel 19 "Approvals, by decision" "bargauge" (pos 0 40 8 8) [
              {
                expr = "sort_desc(sum by (choice) (increase(hermes_approval_count_total[$__range])))";
                legendFormat = "{{choice}}";
                instant = true;
              }
            ] bargauge)
            (panel 20 "Waiting for an approval" "timeseries" (pos 8 40 8 8)
              (quantiles "hermes_approval_wait_duration_seconds" "choice")
              (
                seconds
                // {
                  description = "How long Hermes waited for a decision: seconds for the decision model, longer when it asked you.";
                }
              )
            )
            (panel 21 "Questions it asked you" "bargauge" (pos 16 40 8 8) [
              {
                expr = "sort_desc(sum by (kind, outcome) (increase(hermes_human_input_count_total[$__range])))";
                legendFormat = "{{kind}}: {{outcome}}";
                instant = true;
              }
            ] bargauge)

            (row 22 "Behind the scenes" 48)
            (panel 23 "Subagents" "timeseries" (pos 0 49 8 8) [
              {
                expr = "sum by (role, status) (increase(hermes_subagent_count_total[$__rate_interval]))";
                legendFormat = "{{role}} {{status}}";
              }
            ] bars)
            (panel 24 "Background jobs" "timeseries" (pos 8 49 8 8)
              [
                {
                  expr = "sum by (aux_task, status) (increase(hermes_auxiliary_count_total[$__rate_interval]))";
                  legendFormat = "{{aux_task}} {{status}}";
                }
              ]
              (
                bars
                // {
                  description = "Titles, compaction, vision, approvals and the like, made beside the conversation.";
                }
              )
            )
            (panel 25 "Failed model requests" "timeseries" (pos 16 49 8 8) [
              {
                expr = "sum by (model, status_class, error_type) (increase(hermes_api_error_count_total[$__rate_interval]))";
                legendFormat = "{{model}} {{status_class}} {{error_type}}";
              }
              {
                expr = "sum by (model) (increase(hermes_retry_count_total[$__rate_interval]))";
                legendFormat = "{{model}} retried";
              }
            ] bars)
            (panel 26 "ChatGPT, at API prices" "stat" (pos 0 57 8 5)
              [
                {
                  expr = ''sum by (model) (increase({__name__=~"hermes_cost_usage.*_total"}[$__range]))'';
                  legendFormat = "{{model}}";
                }
              ]
              {
                description = "Hermes' estimate of what ChatGPT's calls would cost at API prices. The subscription covers them; this shows how much of it research uses. Local models have no price.";
                fieldConfig.defaults = {
                  unit = "currencyUSD";
                  decimals = 2;
                  noValue = "none yet";
                };
                options = {
                  reduceOptions.calcs = [ "lastNotNull" ];
                  graphMode = "none";
                  colorMode = "none";
                };
              }
            )
            (panel 27 "Busy time" "stat" (pos 8 57 8 5)
              [ { expr = "sum(increase(hermes_active_time_seconds_total[$__range]))"; } ]
              {
                description = "Time Hermes spent working on turns.";
                fieldConfig.defaults.unit = "s";
                options = {
                  reduceOptions.calcs = [ "lastNotNull" ];
                  graphMode = "none";
                  colorMode = "none";
                };
              }
            )
            (panel 28 "Sessions" "stat" (pos 16 57 8 5)
              [
                {
                  expr = "sum by (platform) (increase(hermes_session_count_total[$__range]))";
                  legendFormat = "{{platform}}";
                }
              ]
              {
                fieldConfig.defaults = {
                  unit = "short";
                  decimals = 0;
                };
                options = {
                  reduceOptions.calcs = [ "lastNotNull" ];
                  graphMode = "none";
                  colorMode = "none";
                };
              }
            )

            # The same models seen from nabu's side (model-metrics.nix): llama-swap's names are Hermes' model names.
            (row 31 "Model server" 62)
            (panel 32 "Loaded models" "state-timeline" (pos 0 63 24 5)
              [
                {
                  expr = "max by (model) (llamaswap_model_loaded)";
                  legendFormat = "{{model}}";
                }
              ]
              {
                description = "Which models llama-swap had loaded, Radiance's main included. A turn that starts while its model is unloaded waits for it to load; main stays loaded, but takes about 75 s to come back after a restart of Radiance.";
                options = {
                  showValue = "never";
                  mergeValues = true;
                };
              }
            )
            (panel 33 "Waiting for the model" "timeseries" (pos 0 68 12 8)
              [
                {
                  expr = "sum by (model) (llamacpp:requests_deferred) or sum by (model) (vllm:num_requests_waiting)";
                  legendFormat = "{{model}} requests waiting";
                }
                {
                  expr = "histogram_quantile(0.95, sum by (le, model) (rate(hermes_api_time_to_first_chunk_seconds_bucket[$__rate_interval])))";
                  legendFormat = "{{model}} Hermes' first token (p95)";
                }
              ]
              {
                description = "Requests queued on each model server (any tool's), beside how long Hermes waited for its first token. A slow first token with requests waiting means Hermes was queued behind something else.";
                fieldConfig = {
                  defaults.unit = "short";
                  overrides = [
                    {
                      matcher = {
                        id = "byFrameRefID";
                        options = "B";
                      };
                      properties = [
                        {
                          id = "unit";
                          value = "s";
                        }
                        {
                          id = "custom.axisPlacement";
                          value = "right";
                        }
                      ];
                    }
                  ];
                };
              }
            )
            (panel 34 "Hermes' share of each model's work" "bargauge" (pos 12 68 12 8)
              [
                {
                  expr = ''clamp_max(sum by (model) (increase(hermes_token_usage_total{token_type="output"}[$__range])) / (sum by (model) (increase(llamacpp:tokens_predicted_total[$__range])) or sum by (model) (increase(vllm:generation_tokens_total[$__range]))), 1)'';
                  legendFormat = "{{model}} written";
                  instant = true;
                }
                {
                  expr = ''clamp_max((sum by (model) (increase(hermes_token_usage_total{token_type="input"}[$__range])) - (sum by (model) (increase(hermes_token_usage_total{token_type="cacheRead"}[$__range])) or sum by (model) (increase(hermes_token_usage_total{token_type="input"}[$__range])) * 0)) / (sum by (model) (increase(llamacpp:prompt_tokens_total[$__range])) or sum by (model) (increase(radiance:prefill_tokens_total[$__range]))), 1)'';
                  legendFormat = "{{model}} read";
                  instant = true;
                }
              ]
              {
                description = "Hermes' tokens as a share of everything each model server did, over the dashboard's time range; the rest is Obsidian Copilot, Zed, the Gazette and the like. Read counts only prompt the server had to read, not what it had cached. Rough over short ranges.";
                fieldConfig.defaults = {
                  unit = "percentunit";
                  min = 0;
                  max = 1;
                };
                options = {
                  displayMode = "gradient";
                  orientation = "horizontal";
                };
              }
            )

            (row 29 "Recent turns" 76)
            {
              id = 30;
              title = "Recent turns (click one for its tree of calls)";
              type = "table";
              gridPos = pos 0 77 24 10;
              datasource = tempo;
              targets = [
                {
                  datasource = tempo;
                  refId = "A";
                  queryType = "traceql";
                  query = ''{ name = "agent" }'';
                  limit = 25;
                  tableType = "traces";
                }
              ];
            }

            # Simpler cuts for the homepage's AI tab (homepage.nix), which frames panels by id. Tokens per minute above
            # splits every model by token type, ten lines at a glance; this is one line a model. Cached tokens are
            # already in input, so only input and output count.
            (row 35 "On the homepage" 87)
            (panel 36 "Tokens per minute, by model" "timeseries" (pos 0 88 24 8) [
              {
                expr = ''sum by (model) (rate(hermes_token_usage_total{token_type=~"input|output"}[$__rate_interval])) * 60'';
                legendFormat = "{{model}}";
              }
            ] { fieldConfig.defaults.unit = "short"; })
          ];
        }
      );
    in
    {
      observability.dashboards = [
        {
          name = "hermes.json";
          path = dashboard;
        }
      ];
    };
}
