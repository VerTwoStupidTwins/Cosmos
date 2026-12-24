# modules/features/hermes/plugins.nix
# Test the same plugins that activation installs for the gateway.
{ config, ... }:
{
  flake.modules.nixos.hermes =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.hermes-agent;
      # Our long-term memory (memory-store.nix serves it). Hermes names a Nix-managed plugin
      # nix-managed-<derivation name>, and that's the provider's name too.
      memoryUrl = config.memory.url;
      memoryPlugin = pkgs.runCommand "cosmos-memory" { } ''
        cp -r ${./memory-plugin} $out
      '';

      # Plugins from Hermes' plugin catalog, at the commits it lists.
      # Compaction without a model call: the summary keeps commands, errors and files, each linked to its message.
      vccPlugin = pkgs.fetchFromGitHub {
        name = "hermes-vcc-engine";
        owner = "danbiocchi";
        repo = "hermes-vcc-engine";
        rev = "d9a16fecde6f276c378a00a484bc5c285e2ba621";
        hash = "sha256-x+84Ifpcy0iivXUz6xG9Vjtf2zN7wsdUeNpa3qXxd5E=";
      };
      # Plan mode: Hermes explores read-only and writes a plan; its writes, terminal and MCP tools wait until the owner
      # approves it.
      planModePlugin = pkgs.fetchFromGitHub {
        name = "plan-mode";
        owner = "100yenadmin";
        repo = "hermes-plan-mode";
        rev = "4619a8dca04451bf628f849897bddf0b90669eb2";
        hash = "sha256-pcJ7tKqfJZA0xuTqysTze8VUDda9i3052b+5jg0mCnU=";
      };
      # Obsidian's own skills, for writing the vault's Markdown, Bases and Canvas files properly. Only those three:
      # the CLI skill needs the desktop app, which lugh doesn't run; Headless signs into the Obsidian account, and the
      # vault's sync isn't Hermes' business; Defuddle and Knap install npm packages when first used.
      obsidianPlugin =
        let
          src = pkgs.fetchFromGitHub {
            owner = "obsidianmd";
            repo = "obsidian-skills";
            rev = "a53f5910cd68e7bad88ea52f2f4eb95b9aa40800";
            hash = "sha256-CBBR/Q9DlnSIypdWtaF+usOjHb8Pt0NP+E+LUgAoaIg=";
          };
        in
        pkgs.runCommand "obsidian" { } ''
          mkdir -p $out/skills
          cp ${src}/plugins/obsidian/{plugin.json,LICENSE} $out/
          cp -r ${src}/plugins/obsidian/skills/{obsidian-markdown,obsidian-bases,json-canvas} $out/skills/
        '';
      # For design subagents (the design route, research-routing): our ui-design skill (hermes/design-skills), and
      # Anthropic's frontend-design beside it, as published. An Agent Plugin like Obsidian's, linked the same way.
      designSkillsPlugin =
        let
          anthropic = pkgs.fetchFromGitHub {
            owner = "anthropics";
            repo = "skills";
            rev = "c82f95bc9d46711013adb11f692bcd915f559ce0";
            hash = "sha256-nRGOpLtU+chTbXIm5j9nKTLWFhGz4I16NF3f0GAZibU=";
          };
        in
        pkgs.runCommand "design-skills" { } ''
          cp -r ${./design-skills} $out
          chmod -R u+w $out
          cp -r ${anthropic}/skills/frontend-design $out/skills/
        '';
      # OpenTelemetry for every turn: model and API calls (tokens, cost, timing), tools, approvals and subagents, as
      # traces to Tempo and metrics to Prometheus on this host (observability.nix). Its Python needs come from Hermes'
      # own otlp group (extraDependencyGroups below); the gRPC exporter and PyYAML are dropped from its list, since it
      # loads gRPC only for a gRPC backend and reads YAML with Hermes' ruamel when PyYAML is missing.
      otelPlugin =
        let
          src = pkgs.fetchFromGitHub {
            owner = "briancaffey";
            repo = "hermes-otel";
            rev = "e23f1d21d8c4d6898ec2bc295fd4fc63d02378f8";
            hash = "sha256-v7vfM9AB9KGClpNxWUuaOqWWY/NwRnD7yinK1QLAIzQ=";
          };
        in
        # Its dashboard tab imports it as hermes_otel, a folder name it doesn't have here (nix-managed-hermes_otel), so
        # the patch loads it from its own folder.
        pkgs.runCommand "hermes_otel" { nativeBuildInputs = [ pkgs.patch ]; } ''
          cp -r ${src}/hermes_otel $out
          chmod -R u+w $out
          sed -i -e '/opentelemetry-exporter-otlp-proto-grpc/d' -e '/PyYAML/d' $out/plugin.yaml $out/requirements.txt
          patch -d $out -p1 < ${./otel-dashboard-import.patch}
        '';
      # Where the traces and metrics go, and how much of each conversation they carry: previews (1,200 characters)
      # of prompts, replies and tool input and output, not whole conversations.
      otelConfig = (pkgs.formats.yaml { }).generate "hermes_otel.yaml" {
        project_name = "hermes-agent";
        content_capture = "preview";
        backends = [
          {
            type = "otlp";
            name = "lugh";
            endpoint = "http://127.0.0.1:4318/v1/traces";
            metrics = true;
            metrics_endpoint = "http://127.0.0.1:9090/api/v1/otlp/v1/metrics";
            # Hermes' logs are already in Loki, from the journal.
            logs = false;
          }
        ];
      };
      # Ours: research, design and planning subagents on ChatGPT, coding as the code profile, every other subagent local.
      researchRoutingPlugin = pkgs.runCommand "research-routing" { } ''
        cp -r ${./research-routing} $out
      '';
      # Ours: design_review, Gemini 4 Neon's critique of UI screenshots, through the official Antigravity CLI and the
      # owner's Google AI Pro plan, which no Hermes provider can use. Gemini did the desktop's look better than Claude.
      designReviewPlugin = pkgs.runCommand "design-review" { } ''
        cp -r ${./design-review} $out
      '';

      # Hermes' home as the activation leaves it, for the check below: every plugin under the name it has there.
      pluginsDir = pkgs.linkFarm "hermes-plugins" (
        map (plugin: {
          name = "nix-managed-${lib.getName plugin}";
          path = plugin;
        }) cfg.extraPlugins
        ++ [
          {
            name = "obsidian";
            path = obsidianPlugin;
          }
          {
            name = "design-skills";
            path = designSkillsPlugin;
          }
        ]
      );
      # One real turn with these settings and plugins against a stand-in for nabu (hermes/plugin-check.py). No MCP
      # servers (they need this host), and no dashboard address (it needs the sign-in secrets). CI builds it
      # (checks.x86_64-linux.hermes-plugins, below).
      pluginCheck =
        pkgs.runCommand "hermes-plugin-check"
          {
            nativeBuildInputs = [
              cfg.package
              cfg.package.hermesVenv
            ];
            settings = builtins.toJSON (
              removeAttrs cfg.settings [
                "mcp_servers"
                "dashboard"
              ]
            );
            passAsFile = [ "settings" ];
          }
          ''
            export HOME=$TMPDIR/home HERMES_HOME=$TMPDIR/home/.hermes
            mkdir -p $HERMES_HOME/plugins
            cp -rL --no-preserve=mode ${pluginsDir}/. $HERMES_HOME/plugins/
            python3 ${./plugin-check.py} $settingsPath ${cfg.settings.model.base_url}
            touch $out
          '';
    in
    {
      # Activation links these two directly because they lack plugin.yaml.
      _module.args.hermesLinkedPlugins = { inherit obsidianPlugin designSkillsPlugin; };
      system.build.hermesPluginCheck = pluginCheck;
      services.hermes-agent = {
        environment.COSMOS_MEMORY_URL = memoryUrl;
        # The memory provider (hermes/memory-plugin): recall for every message, every exchange stored, memory_* tools.
        extraPlugins = [
          memoryPlugin
          vccPlugin
          planModePlugin
          researchRoutingPlugin
          designReviewPlugin
          otelPlugin
        ];
        # The OpenTelemetry SDK and OTLP/HTTP exporter, for hermes_otel.
        extraDependencyGroups = [ "otlp" ];
        hermesHomeFiles."hermes_otel.yaml" = otelConfig;
        settings = {
          # Compaction by VCC: no model call, so main's slots stay free (it used to spend minutes on a summary).
          context.engine = "vcc";

          # Plugins that aren't model or memory providers load only when listed. The list doesn't merge across files.
          plugins.enabled = [
            "research-routing"
            "hermes-vcc-engine"
            "plan-mode"
            "obsidian"
            "design-skills"
            "design-review"
            "hermes_otel"
          ];
          # Memory is ours (the memory service and its provider plugin), so Hermes' built-in MEMORY.md and USER.md
          # stay off.
          memory = {
            provider = "nix-managed-${lib.getName memoryPlugin}";
            memory_enabled = false;
            user_profile_enabled = false;
          };
        };
      };
    };
  # Whether Hermes still answers with the plugins pinned here, on lugh's own settings: CI runs it on every change, so an
  # update of Hermes that breaks one fails its pull request (pluginCheck, above).
  flake.checks.x86_64-linux.hermes-plugins =
    config.flake.nixosConfigurations.lugh.config.system.build.hermesPluginCheck;
}
