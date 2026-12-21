# modules/features/hermes.nix
{ config, inputs, ... }:
let
  # The NetBird groups and policies the repo declares (modules/netbird-policies.nix), for the netbird tool's drift view.
  netbirdDeclared = builtins.toJSON config.cosmos.netbird;
  # The dashboard's address. Phones, the desktop app and browsers reach it only over NetBird (web.nix).
  site = "hermes";
  domain = "gatica.one";
  publicUrl = "https://${site}.${domain}";
  inherit (config.flake) nixosConfigurations;
in
{
  # Hermes Agent (github:NousResearch/hermes-agent) on lugh: the gateway that runs the agent, its scheduled jobs and
  # tools, and the backend that the dashboard, Hermes Desktop on tenjin and the Hermes phone app talk to. It thinks with
  # nabu's models through llama-swap. Our own pieces plug in the way they always have: Rust binaries do the work
  # (agent-tools/, MCP servers), and small Python plugins hook them into Hermes.
  flake.modules.nixos.hermes =
    {
      config,
      options,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.hermes-agent;
      port = 9119;

      # nabu's llama-swap, reached through NetBird's CosmosModels policy. The roles are modules/hosts/nabu/llm.nix's.
      models = "http://nabu.netbird.cloud:8080/v1";
      # llama-swap takes no key, but Hermes' OpenAI-style clients refuse to run without one.
      modelKey = "local";
      onNabu = model: timeout: {
        # With base_url set, Hermes calls that endpoint directly and ignores the provider.
        base_url = models;
        api_key = modelKey;
        inherit model timeout;
      };

      # Pocket ID's "Hermes" client (identity.nix; made through its API, cosmos group only, callback
      # https://hermes.gatica.one/auth/callback). The username and password still sign in when Pocket ID can't.
      oidcClientId = "c32ad4e2-65da-445d-8efc-44f8bec9384f";

      # Our long-term memory (memory-store.nix serves it). Hermes names a Nix-managed plugin
      # nix-managed-<derivation name>, and that's the provider's name too.
      memoryUrl = config.memory.url;
      memoryPlugin = pkgs.runCommand "cosmos-memory" { } ''
        cp -r ${./hermes/memory-plugin} $out
      '';

      # The owner's Obsidian vaults, where they sync (notes.nix), and their search indexes (memory-store.nix).
      campaignsVault = config.notes.extraVaultPaths.campaigns;
      # The notes tool serving one vault: its search by meaning, then the serve flags.
      vaultServer = vault: collection: serveArgs: {
        inherit vault;
        command = lib.getExe config.notes.package;
        args = [
          "--vault"
          vault
          "serve"
        ]
        ++ serveArgs
        ++ config.memory.vaultSearchArgs collection
        ++ [
          "--qdrant-key-file"
          config.sops.secrets.qdrant-api-key-hermes.path
        ];
      };

      # Metrics, alerts and logs from every host (agent-tools/observe), read from the observability stack on lugh.
      observe = pkgs.rustPlatform.buildRustPackage {
        pname = "observe";
        version = "0.1.0";
        src = ./agent-tools/observe;
        cargoLock.lockFile = ./agent-tools/observe/Cargo.lock;
        meta.mainProgram = "observe";
      };
      # The NetBird mesh's access settings and their drift from the repo (agent-tools/netbird), read-only.
      netbird = pkgs.rustPlatform.buildRustPackage {
        pname = "netbird";
        version = "0.1.0";
        src = ./agent-tools/netbird;
        cargoLock.lockFile = ./agent-tools/netbird/Cargo.lock;
        meta.mainProgram = "netbird";
      };

      # The figures tool (agent-tools/figures): diagrams Hermes draws as SVG, images from the web and pictures the owner
      # sent, saved into a vault's _attachments/Figures for notes to embed. Add only, like the inbox tools. --art-dir is
      # where the art tool kept the pictures nabu's image model drew until 2026-12-15, still there to keep by name.
      figures = pkgs.rustPlatform.buildRustPackage {
        pname = "figures";
        version = "0.1.0";
        src = ./agent-tools/figures;
        cargoLock.lockFile = ./agent-tools/figures/Cargo.lock;
        meta.mainProgram = "figures";
      };
      figuresServer = vault: {
        inherit vault;
        command = lib.getExe figures;
        args = [
          "--vault"
          vault
          "--art-dir"
          "${cfg.stateDir}/art"
          "--fonts"
          "${pkgs.dejavu_fonts}/share/fonts"
        ];
      };
      # The tools that write the vaults, each run in a unit of its own (hermes-vault-<name>@, below) that may write its
      # vault, while Hermes and everything it runs see the vaults read-only. Hermes reaches each over a socket, so its
      # own file and terminal tools can't change a note around the tools' rules: the inbox and research folders take
      # new notes only, and edits and moves wait for the owner.
      vaultTools = {
        notes = vaultServer config.notes.vault "notes" [ ];
        inbox = vaultServer config.notes.vault "notes" [ "--create-only" ];
        filing = vaultServer config.notes.vault "notes" [ "--filing" ];
        wiki = vaultServer config.notes.vault "notes" [
          "--inbox"
          "Wiki"
          "--create-only"
        ];
        campaign_research = vaultServer campaignsVault "notes-campaigns" [
          "--inbox"
          "Research"
          "--create-only"
        ];
        campaigns = vaultServer campaignsVault "notes-campaigns" [ ];
        campaign_inbox = vaultServer campaignsVault "notes-campaigns" [ "--create-only" ];
        figures = figuresServer config.notes.vault;
        campaign_figures = figuresServer campaignsVault;
      };
      vaultSocket = name: "/run/hermes-vault/${name}.sock";
      # What Hermes runs for a vault tool: a pipe to its socket.
      vaultClient = name: {
        command = lib.getExe pkgs.socat;
        args = [
          "STDIO"
          "UNIX-CONNECT:${vaultSocket name}"
        ];
      };
      # Plugins from Hermes' plugin catalog, at the commits it lists.
      # Nous Research's official provider for Claude through the owner's subscription, via the Claude Code CLI.
      claudePlugin = pkgs.runCommand "claude-subscription-directsdk" { } ''
        cp -r ${
          pkgs.fetchFromGitHub {
            owner = "NousResearch";
            repo = "hermes-official-plugins";
            rev = "968160cec673d7c41b225e51604cc47048ceca8f";
            hash = "sha256-ispIxsQgIYNYUl6i+u6+r254E2dW0JF056Oq7bxUtqg=";
          }
        }/claude-subscription-directsdk $out
      '';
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
          cp -r ${./hermes/design-skills} $out
          chmod -R u+w $out
          cp -r ${anthropic}/skills/frontend-design $out/skills/
        '';
      designsDir = "${cfg.stateDir}/designs";

      # Hermes' own account on Forgejo (forgejo.nix, on this host too), so the pull requests it opens are its own and
      # main's protection can keep it off main. Only Pocket ID signs in to Forgejo's web pages, so the account never
      # signs in there; it works through its token, which forgejo-hermes-account makes once and keeps here, readable by
      # Forgejo and Hermes only. To replace it: delete the token in Forgejo and the file here, then restart that unit.
      forgejo = config.services.forgejo;
      forgejoAccount = "hermes";
      forgejoTokenDir = "/var/lib/hermes-forgejo";
      forgejoToken = "${forgejoTokenDir}/token";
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
          patch -d $out -p1 < ${./hermes/otel-dashboard-import.patch}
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
      # Ours: research subagents on Claude, deep dives on its strongest model, every other subagent local.
      researchRoutingPlugin = pkgs.runCommand "research-routing" { } ''
        cp -r ${./hermes/research-routing} $out
      '';
      # Ours: design_review, Gemini 4 Neon's critique of UI screenshots, through the official Antigravity CLI and the
      # owner's Google AI Pro plan, which no Hermes provider can use. Gemini did the desktop's look better than Claude.
      designReviewPlugin = pkgs.runCommand "design-review" { } ''
        cp -r ${./hermes/design-review} $out
      '';

      hermesHome = "${cfg.stateDir}/.hermes";
      skillsDir = "${hermesHome}/skills";
      claudePluginDir = "${hermesHome}/plugins/${claudePlugin.name}";

      # Hermes copies its bundled skills out of the Nix store with the store's read-only modes, so it can't edit or
      # patch them. The modes aren't part of the hash Hermes uses to spot user edits, so this doesn't stop updates.
      unlockSkills = ''
        if [ -d ${skillsDir} ]; then
          find ${skillsDir} -user hermes \( -type d -o -type f \) ! -perm -u+w,g+w -exec chmod u+w,g+w {} + || true
        fi
      '';

      # The code profile: a second Hermes profile, served by the same gateway (Hermes multiplexes every profile in
      # profiles/), that changes the Cosmos repo in its own clone and opens pull requests (the repo's AGENTS.md says
      # how). The everyday profile hands it work through the code route (research-routing), and Desktop can open it
      # directly. It shares memory (our provider), the Claude login and the MCP servers, but not the vault and
      # figure tools, which coding has no use for. Its skills, sessions and state are its own, kept by Hermes.
      codeProfile = "code";
      codeHome = "${hermesHome}/profiles/${codeProfile}";

      # Run as hermes through sudo (see hermes-history below), so it takes only fixed choices: a profile and SQL on
      # stdin, or a log name and a line count.
      hermesHistory = pkgs.writeShellScript "hermes-history-as-hermes" ''
        set -euo pipefail
        usage() {
          echo "usage: hermes-history sql [default|${codeProfile}] < query.sql" >&2
          echo "       hermes-history logs agent|gateway|errors|gui [lines]" >&2
          exit 2
        }
        case "''${1:-}" in
          sql)
            case "''${2:-default}" in
              default) db=${hermesHome}/state.db ;;
              ${codeProfile}) db=${codeHome}/state.db ;;
              *) usage ;;
            esac
            exec ${lib.getExe pkgs.sqlite} -readonly -safe "$db"
            ;;
          logs)
            case "''${2:-}" in
              agent | gateway | errors | gui) ;;
              *) usage ;;
            esac
            lines=''${3:-200}
            [[ $lines =~ ^[0-9]+$ ]] || usage
            exec ${pkgs.coreutils}/bin/tail -n "$lines" ${hermesHome}/logs/"$2".log
            ;;
          *) usage ;;
        esac
      '';
      cosmosClone = "${cfg.workingDirectory}/Cosmos";
      codeSettings = lib.recursiveUpdate cfg.settings {
        # Its terminal starts in the clone, which also makes the clone a trusted workspace, so rust-analyzer and the
        # other language servers that run project code check each edit there.
        terminal.cwd = cosmosClone;
        lsp.trusted_workspaces = [ cosmosClone ];
        # /rollback, from snapshots taken before each edit and destructive command.
        checkpoints.enabled = true;
        mcp_servers =
          lib.genAttrs
            [
              "notes"
              "inbox"
              "filing"
              "wiki"
              "campaign_research"
              "campaigns"
              "campaign_inbox"
              "figures"
              "campaign_figures"
              "blender"
              "freecad"
              "hosts"
              "incidents"
            ]
            (_: {
              enabled = false;
            });
        plugins.enabled = lib.remove "obsidian" cfg.settings.plugins.enabled;
        # It runs on main like the everyday profile, but thinks briefly: with a plan from Claude its job is mostly
        # applying a diff, and a small fix without one still gets some reasoning. Thinking is chosen per request, so it
        # shares the loaded main with chats thinking at high. Its own subagents, for bounded pieces of a change, don't
        # think at all (main answered in 4 tokens without, 57 with). They had a coding model on lugh's B580 until
        # 2026-12-12, which Wolf stopped mid-task whenever a game streamed. Planning stays on Claude; it never hands
        # work to itself.
        agent.reasoning_overrides.main = "low";
        # No cap on rounds: a change to the repo can take many, and the caps below stop the loops it has had.
        agent.max_turns = null;
        # Its own name for nabu, for two request settings only coding gets. On 2026-12-12 a homepage change ran 80
        # minutes: past about 65K of context main began thinking in circles (40,571 tokens in one 587 s step) until
        # Hermes' repetition guard cut it, 10 minutes into a loop. The cap ends any one step after 8,192 tokens
        # (about 2 minutes on main); a longer answer carries on in the next request, where the guard checks it. The
        # presence penalty completes the Qwen sampling preset main already runs with (temperature 1.0, top-p 0.95,
        # top-k 20), which pairs it with 1.5 against endless repetition; llama.cpp applies it over the last 64
        # tokens only, so code copied from earlier in the context isn't penalised.
        providers.nabu-code = {
          base_url = models;
          api_key = modelKey;
          extra_body = {
            max_tokens = 8192;
            presence_penalty = 1.5;
          };
        };
        model.provider = "nabu-code";
        delegation = {
          reasoning_effort = "none";
          backends.research-routing.code_profile = null;
        };
      };
      # Hermes' own merge (Nix's keys win, keys Hermes wrote are kept), as for the default profile's config.yaml.
      configMerge = import "${inputs.hermes-agent}/nix/configMergeScript.nix" { inherit pkgs; };

      # Hermes' home as the activation leaves it, for the check below: every plugin under the name it has there.
      pluginsDir = pkgs.linkFarm "hermes-plugins" (
        map (plugin: {
          name = "nix-managed-${lib.getName plugin}";
          path = plugin;
        }) cfg.extraPlugins
        ++ [
          {
            name = claudePlugin.name;
            path = claudePlugin;
          }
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
            python3 ${./hermes/plugin-check.py} $settingsPath ${models}
            touch $out
          '';

      # Git asks this for the clone's credentials: Hermes' Forgejo account and its token.
      forgejoCredentials = pkgs.writeShellScript "forgejo-credentials" ''
        [ "$1" = get ] || exit 0
        echo username=${forgejoAccount}
        echo "password=$(cat ${forgejoToken})"
      '';

    in
    {
      imports = [ inputs.hermes-agent.nixosModules.default ];

      system.build.hermesPluginCheck = pluginCheck;

      sops.secrets = {
        # Hermes Desktop on tenjin presents it, so it's shared (common.yaml).
        hermes-desktop-token = {
          sopsFile = ../../secrets/common.yaml;
          owner = "hermes";
          mode = "0400";
          restartUnits = [ "hermes-backend.service" ];
        };
        tavily-api-key.sopsFile = ../../secrets/common.yaml;
        # The read-only NetBird token (CosmosAuditor, netbird-api.nix), for the netbird tool. Hermes starts its MCP
        # servers itself, so the file has to be readable by hermes.
        netbird-api-token-hermes = {
          sopsFile = ../../secrets/common.yaml;
          key = "netbird-api-token";
          owner = "hermes";
          mode = "0400";
        };
        # Grafana (a Viewer service account, mcp-hermes) for its MCP server. Forgejo's token is Hermes' own account's
        # (forgejoToken, above), not a secret here.
        grafana-mcp-token = {
          sopsFile = ../../secrets/${config.networking.hostName}.yaml;
          owner = "hermes";
          mode = "0400";
        };
        # Qdrant's key again, for the wiki tool's search by meaning: Hermes starts its MCP servers itself, so they get
        # no systemd credentials.
        qdrant-api-key-hermes = {
          sopsFile = ../../secrets/${config.networking.hostName}.yaml;
          key = "qdrant-api-key";
          owner = "hermes";
          mode = "0400";
        };
        # The dashboard's own sign-in, for when Pocket ID is down or an app can't use it.
        hermes-dashboard-password.sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        hermes-dashboard-secret.sopsFile = ../../secrets/${config.networking.hostName}.yaml;
      }
      // lib.optionalAttrs (oidcClientId != null) {
        hermes-oidc-secret.sopsFile = ../../secrets/${config.networking.hostName}.yaml;
      };

      # Activation copies this into Hermes' .env, which Hermes reads only when it starts.
      sops.templates."hermes.env" = {
        content = ''
          TAVILY_API_KEY=${config.sops.placeholder.tavily-api-key}
          HERMES_DASHBOARD_BASIC_AUTH_USERNAME=twins
          HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=${config.sops.placeholder.hermes-dashboard-password}
          HERMES_DASHBOARD_BASIC_AUTH_SECRET=${config.sops.placeholder.hermes-dashboard-secret}
        ''
        + lib.optionalString (oidcClientId != null) ''
          HERMES_DASHBOARD_OIDC_ISSUER=https://id.${domain}
          HERMES_DASHBOARD_OIDC_CLIENT_ID=${oidcClientId}
          HERMES_DASHBOARD_OIDC_CLIENT_SECRET=${config.sops.placeholder.hermes-oidc-secret}
        '';
        restartUnits = [
          "hermes-agent.service"
          "hermes-backend.service"
        ];
      };

      # The dashboard, through nginx with the wildcard certificate. Nothing signs in in front of it: the desktop and
      # phone apps bring their own credentials, and the dashboard asks everyone else to sign in.
      web.sites.${site} = {
        inherit port;
        healthPath = "/api/health";
        websockets = true;
        # Desktop attachments arrive in one frame of up to 384 MiB.
        extraConfig = ''
          client_max_body_size 400m;
          proxy_read_timeout 1h;
          proxy_send_timeout 1h;
        '';
        homepage = {
          name = "Hermes";
          group = "Hermes";
          icon = "mdi-robot-happy-outline";
          description = "The agent: chats, memory, skills, schedules";
        };
      };

      topology.self.services.hermes = {
        name = "Hermes";
        info = "${site}.${domain}";
        details.role.text = "The homelab's agent: desktop, phone and web chats, thinking with nabu's models.";
      };

      monitor.units = [
        "hermes-agent"
        "hermes-backend"
      ];

      # Lets twins read Hermes' config, logs and skills, and add skills to its skills folder.
      users.users.twins.extraGroups = [ "hermes" ];

      # notes: reading the vaults (notes.nix), which only the vault tools' own units write (vaultTools).
      # systemd-journal: the host monitor reads logs.
      users.users.hermes.extraGroups = [
        "notes"
        "systemd-journal"
      ];

      # Reading Hermes' chats and logs, to review its work. The home is the group's to read (2750, below), but Hermes
      # sets it back to 0700 whenever it saves a credential or Desktop's lease (secure_parent_dir), so on 2026-12-13
      # a review lost access mid-afternoon. This reads as hermes instead, without a password and without loosening
      # Hermes' own lock: SQL from stdin against a profile's state.db, read-only and in sqlite3's safe mode (no
      # .shell, .system, ATTACH or writes), or the tail of one of its logs.
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "hermes-history" ''
          exec /run/wrappers/bin/sudo -u hermes ${hermesHistory} "$@"
        '')
      ];
      security.sudo.extraRules = [
        {
          users = [ "twins" ];
          runAs = "hermes";
          commands = [
            {
              command = toString hermesHistory;
              options = [ "NOPASSWD" ];
            }
          ];
        }
      ];

      # With twins in the group, Hermes counts a group-writable home as unsafe and refuses to reach its gateway, which
      # fails every cron job. The module makes the home 2770 at boot (tmpfiles) and on every switch (activation), so
      # both are overridden: tmpfiles keeps the first line for a path, and this script runs after the module's.
      systemd.tmpfiles.rules = lib.mkBefore [
        # Forgejo writes Hermes' token here, and the setgid bit gives the file Hermes' group.
        "d ${forgejoTokenDir} 2750 ${forgejo.user} hermes - -"
        "d ${hermesHome} 2750 hermes hermes - -"
        # Design subagents' mock-ups and screenshots.
        "d ${designsDir} 2750 hermes hermes - -"
      ];
      #
      # Hermes stages a model-provider plugin by copying it and renaming the copy into place, which fails for a
      # read-only directory from the Nix store (extraPlugins). The Claude provider gets a writable copy instead, made
      # fresh on every boot and switch; its timestamps are kept, so Hermes sees it as changed only when it is.
      # Obsidian's plugin is an Agent Plugin (plugin.json, no plugin.yaml), which extraPlugins refuses, so it's linked
      # here too.
      system.activationScripts.hermes-home-private = lib.stringAfter [ "hermes-agent-setup" ] ''
        chmod 2750 ${hermesHome}
        ${unlockSkills}
        rm -rf ${claudePluginDir}
        cp -r --no-preserve=mode --preserve=timestamps ${claudePlugin} ${claudePluginDir}
        chown -R hermes:hermes ${claudePluginDir}
        ln -sfn ${obsidianPlugin} ${hermesHome}/plugins/obsidian
        ln -sfn ${designSkillsPlugin} ${hermesHome}/plugins/design-skills

        # The code profile (codeSettings), refreshed on every boot and switch: its config merged like the default's,
        # and the default's .env, SOUL.md and plugins copied over, since Hermes reads them per profile and the
        # plugins' links into the Nix store would otherwise go stale. Writing config.yaml is what makes the folder
        # a profile, the first time. Its home is kept out of the group's reach like the default's (2750): Hermes counts
        # a group-writable home as unsafe and won't relay Desktop's or the dashboard's chats to its gateway.
        install -d -o hermes -g hermes -m 2750 ${codeHome}
        chmod 2750 ${codeHome}
        ${configMerge} ${pkgs.writeText "code-config.json" (builtins.toJSON codeSettings)} ${codeHome}/config.yaml
        chown hermes:hermes ${codeHome}/config.yaml
        chmod 0660 ${codeHome}/config.yaml
        install -o hermes -g hermes -m 0600 ${hermesHome}/.env ${codeHome}/.env
        install -o hermes -g hermes -m 0640 ${hermesHome}/SOUL.md ${codeHome}/SOUL.md
        # The tracing plugin's config (without it the code profile's turns never reached Tempo) and the homelab map.
        install -o hermes -g hermes -m 0640 ${hermesHome}/hermes_otel.yaml ${codeHome}/hermes_otel.yaml
        install -o hermes -g hermes -m 0640 ${hermesHome}/homelab-map.md ${codeHome}/homelab-map.md
        rm -rf ${codeHome}/plugins
        cp -a ${hermesHome}/plugins ${codeHome}/plugins
        rm -f ${codeHome}/plugins/obsidian
        chown -hR hermes:hermes ${codeHome}/plugins
      '';

      # Hermes copies new bundled skills as it starts, so each start also unlocks the ones the previous start copied.
      # The repo carries no skills: they're Hermes' own, kept in its state and changed only by Hermes or the owner.
      # Conversations start with memory's core block, so Hermes waits for the memory service.
      systemd.services = {
        # The forgejo MCP server reads Hermes' Forgejo token as it starts.
        hermes-agent = {
          preStart = lib.mkAfter unlockSkills;
          after = [
            "memory.service"
            "forgejo-hermes-account.service"
          ];
          wants = [
            "memory.service"
            "forgejo-hermes-account.service"
          ];
        };
        hermes-backend = {
          after = [
            "memory.service"
            "forgejo-hermes-account.service"
          ];
          wants = [
            "memory.service"
            "forgejo-hermes-account.service"
          ];
        };

        # The code profile's clone of Cosmos (cosmosClone), over HTTPS as Hermes' Forgejo account, committing as
        # Hermes, unsigned (main doesn't require signatures; Hermes never pushes to it). Made once, then left to
        # Hermes; the dev shell installs the Git hooks. It retries until the account is a collaborator on the repo.
        hermes-cosmos-clone = {
          description = "Hermes' clone of the Cosmos repo";
          after = [
            "forgejo-hermes-account.service"
            "network-online.target"
          ];
          wants = [
            "forgejo-hermes-account.service"
            "network-online.target"
          ];
          wantedBy = [ "multi-user.target" ];
          startLimitIntervalSec = 0;
          path = [
            pkgs.git
            config.nix.package
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            Restart = "on-failure";
            RestartSec = 60;
            User = "hermes";
            Group = "hermes";
          };
          script = ''
            set -euo pipefail
            if [ ! -d ${cosmosClone}/.git ]; then
              git -c credential.helper=${forgejoCredentials} clone https://git.gatica.one/twins/Cosmos.git ${cosmosClone}
            fi
            cd ${cosmosClone}
            git config credential.helper ${forgejoCredentials}
            git config user.name Hermes
            git config user.email ${forgejoAccount}@git.gatica.one
            git config commit.gpgsign false
            git config tag.gpgsign false
            nix develop --command true || echo "The dev shell didn't load, so the Git hooks aren't installed" >&2
          '';
        };

        # Hermes' Forgejo account and its token (forgejoToken), made with Forgejo's own admin commands once Forgejo has
        # started, the way forgejo-setup makes the sign-in source. Each is made only when it's missing. The token may
        # push and open pull requests on repos the account collaborates on (the owner adds it to Cosmos with Write),
        # and main's branch protection keeps it to other branches.
        forgejo-hermes-account = {
          description = "Hermes' account and token on Forgejo";
          after = [ "forgejo.service" ];
          requires = [ "forgejo.service" ];
          wantedBy = [ "forgejo.service" ];
          partOf = [ "forgejo.service" ];
          startLimitIntervalSec = 0;
          environment = {
            inherit (config.systemd.services.forgejo.environment)
              USER
              HOME
              FORGEJO_WORK_DIR
              FORGEJO_CUSTOM
              ;
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            Restart = "on-failure";
            RestartSec = 15;
            User = forgejo.user;
            Group = forgejo.group;
            WorkingDirectory = forgejo.stateDir;
            UMask = "0027";
          };
          script =
            let
              exe = lib.getExe forgejo.package;
            in
            ''
              set -euo pipefail
              if ! ${exe} admin user list | ${lib.getExe pkgs.gawk} '$2 == "${forgejoAccount}" { found = 1 } END { exit !found }'; then
                ${exe} admin user create --username ${forgejoAccount} --fullname Hermes \
                  --email ${forgejoAccount}@git.gatica.one --random-password --must-change-password=false
              fi
              if [ ! -s ${forgejoToken} ]; then
                ${exe} admin user generate-access-token --username ${forgejoAccount} \
                  --token-name "hermes-$(date +%F)" --scopes write:repository,write:issue,read:user --raw \
                  > ${forgejoToken}.new
                mv ${forgejoToken}.new ${forgejoToken}
              fi
            '';
        };
      }
      # Each vault tool (vaultTools): one instance per connection, talking MCP over the socket, as hermes but able to
      # write only its own vault.
      // lib.mapAttrs' (
        name: tool:
        lib.nameValuePair "hermes-vault-${name}@" {
          description = "Hermes' ${name} vault tool";
          serviceConfig = {
            ExecStart = lib.escapeShellArgs ([ tool.command ] ++ tool.args);
            StandardInput = "socket";
            StandardOutput = "socket";
            StandardError = "journal";
            User = "hermes";
            Group = "hermes";
            SupplementaryGroups = [ "notes" ];
            # New notes and figures stay writable by the notes group, for the vault's sync.
            UMask = "0007";
            ProtectSystem = "strict";
            ReadWritePaths = [ tool.vault ];
            ProtectHome = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
        }
      ) vaultTools;
      systemd.sockets = lib.mapAttrs' (
        name: _:
        lib.nameValuePair "hermes-vault-${name}" {
          wantedBy = [ "sockets.target" ];
          listenStreams = [ (vaultSocket name) ];
          socketConfig = {
            Accept = true;
            SocketUser = "hermes";
            SocketGroup = "hermes";
            SocketMode = "0600";
          };
        }
      ) vaultTools;

      services.hermes-agent = {
        enable = true;
        addToSystemPackages = true;

        # The flake builds Hermes without a version, so it calls itself 0.0.0, and plugins that ask for a minimum
        # Hermes (VCC, the Claude provider, plan mode) are skipped. This is the release the pinned commit builds on:
        # `git describe --tags --match 'v[0-9]*' <rev>` in Hermes' repo. Update it with the flake input.
        package = options.services.hermes-agent.package.default.override { version = "1.0.8"; };

        # The dashboard (with everything Hermes Desktop and the phone app use), on loopback behind nginx.
        # dashboard.public_url below makes Hermes trust that name and ask for sign-in.
        backend = {
          mode = "dashboard";
          host = "127.0.0.1";
          inherit port;
          sessionTokenFile = config.sops.secrets.hermes-desktop-token.path;
        };

        environment = {
          # Voice messages go to nabu's Whisper through Hermes' OpenAI-style transcription, which also needs a key.
          STT_OPENAI_BASE_URL = models;
          VOICE_TOOLS_OPENAI_KEY = modelKey;
          COSMOS_MEMORY_URL = memoryUrl;
          CLAUDE_SUBSCRIPTION_DIRECTSDK_COMMAND = lib.getExe pkgs.claude-code;
          # Signed in once as the hermes user, in a terminal (it prints a Google link and reads the code back):
          # sudo -u hermes -H agy -p hello. The login stays in /var/lib/hermes/.gemini.
          COSMOS_AGY_COMMAND = lib.getExe pkgs.antigravity-cli;
          # High rather than xhigh: about a minute a review, and it found everything planted in a test panel.
          COSMOS_DESIGN_REVIEW_MODEL = "gemini-4-neon-high";
        };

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
        environmentFiles = [ config.sops.templates."hermes.env".path ];

        extraPackages = [
          # The code profile's tools for the Cosmos repo: Git, and the language servers whose diagnostics Hermes
          # adds to each edit (nixd for Nix, rust-analyzer with the Rust toolchain for agent-tools/, ty for the
          # Python plugins, shellcheck for scripts).
          pkgs.git
          pkgs.nixd
          pkgs.rust-analyzer
          pkgs.cargo
          pkgs.rustc
          pkgs.rustfmt
          pkgs.clippy
          pkgs.ty
          pkgs.shellcheck
          # Converts audio for voice messages.
          pkgs.ffmpeg-headless
          # PDF pages to images (pdftoppm) and text (pdftotext), and image crops and resizes, so drawings in specs
          # reach the vision model. Without them Hermes spent most of an hour on 2026-12-14 pip-installing PyMuPDF
          # into a temporary venv to read one figure.
          pkgs.poppler-utils
          pkgs.imagemagick
          # Commands its terminal reached for and didn't find (state.db, up to 2026-12-14): python3, curl, jq,
          # file, which, strings, xxd, and nix to evaluate a change to the Cosmos repo before opening a pull request.
          # Its code tool has its own Python; this one is for scripts run from the terminal.
          pkgs.python3
          pkgs.curl
          pkgs.jq
          pkgs.file
          pkgs.which
          pkgs.binutils
          pkgs.tinyxxd
          pkgs.nix
          # Searching, archives and diffs, which coreutils, findutils, grep and sed alone don't cover.
          pkgs.ripgrep
          pkgs.gawk
          pkgs.diffutils
          pkgs.gnutar
          pkgs.gzip
          pkgs.unzip
          # The Claude plugin sends every request through the official CLI, which holds the login. Log in once as
          # the hermes user: sudo -u hermes -H claude auth login
          pkgs.claude-code
          # The design reviewer's CLI, here so the hermes user can sign it in.
          pkgs.antigravity-cli
        ];

        # Our tools, each a Rust MCP server over stdio. Hermes names their tools mcp__<server>__<tool>.
        # The homelab, read-only: metrics, alerts and logs from every host; this host's health, services, hardware and
        # config (the host monitor, monitor.nix); and who can reach what over NetBird. None of them can change anything.
        mcpServers.observe.command = lib.getExe observe;
        mcpServers.monitor = {
          command = lib.head config.monitor.command;
          args = lib.tail config.monitor.command;
        };
        mcpServers.netbird = {
          command = lib.getExe netbird;
          args = [
            "--token-file"
            config.sops.secrets.netbird-api-token-hermes.path
            "--declared"
            "${pkgs.writeText "netbird-declared.json" netbirdDeclared}"
          ];
        };
        # From nixpkgs, for every model Hermes uses (Claude's research and design subagents get them too, through Hermes).
        # Tool Search keeps their tools out of the prompt until one is needed. NixOS packages and options; Grafana's
        # metrics, logs, traces and dashboards, reading only; the repos, issues, pull requests and CI on git.gatica.one,
        # as Hermes' own account (forgejoToken), which can't touch main; and current library docs (context7: Upstash's service, so what's looked up leaves the house).
        mcpServers.nixos.command = lib.getExe pkgs.mcp-nixos;
        mcpServers.grafana = {
          command = lib.getExe pkgs.mcp-grafana;
          args = [
            "--disable-write"
            "--disable-admin"
          ];
          env = {
            GRAFANA_URL = "https://grafana.gatica.one";
            GRAFANA_SERVICE_ACCOUNT_TOKEN_FILE = config.sops.secrets.grafana-mcp-token.path;
          };
        };
        # It takes its token only from the environment or its arguments.
        mcpServers.forgejo.command = toString (
          pkgs.writeShellScript "forgejo-mcp" ''
            FORGEJO_ACCESS_TOKEN=$(cat ${forgejoToken}) \
              FORGEJO_URL=https://git.gatica.one exec ${lib.getExe pkgs.forgejo-mcp}
          ''
        );
        mcpServers.context7.command = lib.getExe pkgs.context7-mcp;
        # The Notes vault (its rules: Reference/How this vault works). Reading is free; editing and moving ask the owner
        # first (trust below), since nothing here has an undo.
        mcpServers.notes = vaultClient "notes" // {
          tools.exclude = [
            "create"
            "file_note"
            "discard_note"
          ];
        };
        # New notes go in its Inbox without asking: they never replace a note, and the owner reviews the inbox.
        mcpServers.inbox = vaultClient "inbox" // {
          tools.include = [ "create" ];
        };
        # Filing the Notes inbox, for the nightly job when nobody is there to ask. The owner's review mark is the
        # approval: file_note refuses a note still marked pending and discard_note deletes only one marked delete. A tick
        # in the tasks note is approval too: clear_done archives a note only once all its to-dos are ticked.
        mcpServers.filing = vaultClient "filing" // {
          tools.include = [
            "file_note"
            "discard_note"
            "clear_done"
          ];
        };
        # Research reports go into the Notes vault's Wiki folder: the notes tool reads and searches the whole vault but
        # can only add new notes there, never change one, so it needs no approval.
        mcpServers.wiki = vaultClient "wiki";
        # Research for the game (real geography, history, myth… as inspiration) goes into the campaigns vault's Research
        # folder the same way: add only, so no approval.
        mcpServers.campaign_research = vaultClient "campaign_research";
        # The campaigns vault (D&D 5e 2024 homebrew: Worlds/ and Campaigns/), split the same way: new notes in its inbox
        # freely, edits and moves asked for.
        mcpServers.campaigns = vaultClient "campaigns" // {
          tools.exclude = [ "create" ];
        };
        mcpServers.campaign_inbox = vaultClient "campaign_inbox" // {
          tools.include = [ "create" ];
        };
        # Figures for notes, one server per vault so a figure lands beside the notes that embed it. Research
        # subagents inherit these, so a report can carry its own diagrams and images.
        mcpServers.figures = vaultClient "figures";
        mcpServers.campaign_figures = vaultClient "campaign_figures";

        # Who Hermes is here: identity and voice only, as Hermes' docs ask. How to work (tools, vaults, research) is
        # AGENTS.md in its working directory, which Hermes loads into every chat as project context. The repo owns both;
        # Hermes' own notes go in its skills and memory.
        hermesHomeFiles."SOUL.md" = ./hermes/SOUL.md;
        hermesHomeFiles."hermes_otel.yaml" = otelConfig;
        workingDirectory = "/var/lib/hermes/workspace";
        documents."AGENTS.md" = ./hermes/AGENTS.md;

        settings = {
          # main: Qwen4 35B in Radiance on the 7900 XT (modules/hosts/nabu/llm.nix). A request may reach 262K, but the
          # cache behind all of them holds about one conversation that long, so a conversation compacts at 131K. It
          # doesn't read images here; the vision role (the helper) does.
          model = {
            provider = "custom";
            base_url = models;
            api_key = modelKey;
            default = "main";
            context_length = 131072;
            supports_vision = false;
          };

          # Main thinks at high. Its Qwen4 template takes only off (Hermes' none), low, high and xhigh, and rejected the
          # medium Hermes sends by default (a 400 on each conversation's first turn, then a retry without it). It was
          # xhigh until 2026-12-14: on the same Blender task (cutting three exact holes in a box) xhigh took 37 minutes
          # and ~567K characters of thinking, compacting its context twice before the first cut, and high took 15
          # minutes and ~152K with the same, exact result (the high run also had the first run's lessons in its skill).
          # A chat can still ask for more with /reasoning xhigh. Set for main only, so the Claude routes keep their own
          # defaults; the code profile sets its own.
          agent.reasoning_overrides.main = "high";
          # A message stops after this many model calls, so a loop can't run on unseen. The longest whole chat up to
          # 2026-12-21 took 199, so real work stays under it. Hermes warns the model at three quarters.
          agent.max_turns = 250;
          agent.budget_warning_ratio = 0.75;

          # Subagents run on main too, so no model swap. Research and UI design go to Claude instead (research-routing).
          delegation = {
            model = "main";
            base_url = models;
            api_key = modelKey;
            backend = "research-routing";
            backends.research-routing = {
              # Everyday research, which uses less of the subscription's allowance.
              model = "sonnet";
              # Deep dives, only when asked for one.
              deep_model = "opus";
              # UI design, on the strongest model, with the design skills and the browser to look at its work.
              design_model = "opus";
              designs_dir = designsDir;
              # Planning a change to Cosmos before it's made. The repo is public, so Claude may read it.
              plan_model = "opus";
              # Changes to Cosmos, made by a subagent running as the code profile, in its clone.
              code_profile = codeProfile;
              repo = cosmosClone;
            };
          };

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

          # The decision model approves clearly safe commands, so work can run without the owner (in a background
          # delegation, an unapproved command is blocked rather than asked). Anything it denies or is unsure about asks.
          approvals.mode = "smart";

          # Untrusted servers ask before every tool not marked read-only; our read tools carry that mark.
          mcp_servers = {
            notes.trust = "untrusted";
            campaigns.trust = "untrusted";
          };

          # Memory is ours (the memory service and its provider plugin), so Hermes' built-in MEMORY.md and USER.md
          # stay off.
          memory = {
            provider = "nix-managed-${lib.getName memoryPlugin}";
            memory_enabled = false;
            user_profile_enabled = false;
          };

          auxiliary = {
            # The helper's 96K is less than a conversation, so main compacts its own chats (as llm.nix says).
            compression = onNabu "main" 900 // {
              # A large summary spends minutes reading its prompt with no streamed output.
              no_progress_timeout = 600;
            };
            title_generation = onNabu "helper" 120;
            background_review = onNabu "helper" 300;
            curator = onNabu "helper" 600;
            vision = onNabu "vision" 120;
            # The decision model, through its adapter on nabu (approval-adapter.py): Hermes asks over chat, d1-2B answers
            # through /v1/systemone. Asked as "decision", every check got a 501 and fell back to main.
            approval = onNabu "approval" 30;
          };

          web.backend = "tavily";

          stt = {
            provider = "openai";
            language = "en";
            openai.model = "transcription";
          };

          # Spoken replies come from nabu's speech model (Qwen3-TTS, a voice designed for Hermes) rather than Hermes'
          # default, which sends the text to Microsoft. The voice is also speech's default.
          tts = {
            provider = "openai";
            openai = {
              base_url = models;
              model = "speech";
              voice = "female-b";
            };
          };
          # Hermes Desktop would otherwise call the speech servers itself.
          voice.client_direct = false;

          # Hermes' own Chromium download can't run on NixOS.
          browser.executable_path = lib.getExe pkgs.chromium;

          dashboard.public_url = publicUrl;
        };
      };
    };

  # Whether Hermes still answers with the plugins pinned here, on lugh's own settings: CI runs it on every change, so an
  # update of Hermes that breaks one fails its pull request (pluginCheck, above).
  flake.checks.x86_64-linux.hermes-plugins =
    nixosConfigurations.lugh.config.system.build.hermesPluginCheck;

  # Hermes Desktop on a workstation, connected to lugh's backend.
  flake.modules.nixos.hermes-desktop =
    { config, pkgs, ... }:
    {
      sops.secrets.hermes-desktop-token = {
        sopsFile = ../../secrets/common.yaml;
        owner = "twins";
      };

      environment.systemPackages = [
        # The token is read at launch, because anything passed as extraEnv ends up in the Nix store.
        (inputs.hermes-agent.packages.${pkgs.stdenv.hostPlatform.system}.desktop.override {
          extraEnv.HERMES_DESKTOP_REMOTE_URL = publicUrl;
          extraRun = [
            ''export HERMES_DESKTOP_REMOTE_TOKEN="$(< ${config.sops.secrets.hermes-desktop-token.path})"''
          ];
        })
      ];
    };
}
