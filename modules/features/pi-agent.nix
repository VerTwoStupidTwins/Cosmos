# modules/features/pi-agent.nix
{ config, ... }:
let
  # Every host has the agent's restricted account (base/pi-remote.nix).
  hostNames = builtins.attrNames config.cosmos.hostKeys;
  # What NetBird should allow, for the netbird tool's drift check.
  netbirdDeclared = builtins.toJSON config.cosmos.netbird;
in
{
  # The homelab agent built on Pi (named Hermes where the owner meets it: Telegram, pull requests), on lugh beside the
  # older Hermes until it replaces it; until then everything here is named pi so the two never share a user, unit or
  # folder. Its job is the homelab's health: it watches, investigates, fixes in pull requests, and acts on hosts only
  # within the approvals the owner set (the decision model alone for a short list, the owner for the rest).
  #
  # Built in parts. So far:
  # - its user, and its incident log, a PostgreSQL database that the incidents tool (agent-tools/incidents) keeps and
  #   Grafana reads;
  # - the hosts tool (agent-tools/hosts), its way onto every host with the approval ladder, run as pi-hosts so the
  #   agent never holds the key, with its own database of approvals and commands that the agent can't write; and
  #   pi-approve, the owner's way to answer a request until the chat does it;
  # - the pi CLI for the owner: `pi-lugh` on a desktop opens it on lugh in zellij, with these tools, the homelab
  #   tools Hermes has, memory, and the decision model on every shell command it runs;
  # - the Telegram bridge (agent-tools/telegram), with a topic per incident and approval buttons; and
  # - the always-running agent (pi-agent/src, Pi Durable), which the owner talks to there: the Hermes topic is one
  #   conversation, each incident another, all of them surviving restarts; with memory on its own, as Hermes has it
  #   (the core items, recall before each message, each exchange stored, tagged pi).
  flake.modules.nixos.pi-agent =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      stateDir = "/var/lib/pi";
      incidentsDb = "incidents";
      hostsDb = "pi_hosts";
      # The owner's login on lugh, which may decide approvals.
      owner = "twins";
      psql = "${config.services.postgresql.package}/bin/psql";

      tool =
        name:
        pkgs.rustPlatform.buildRustPackage {
          pname = name;
          version = "0.1.0";
          src = ./agent-tools/${name};
          cargoLock.lockFile = ./agent-tools/${name}/Cargo.lock;
          meta.mainProgram = name;
        };
      # The incident log as an MCP server: open, record steps, close (its summary into memory), search past ones.
      incidents = tool "incidents";
      hosts = tool "hosts";
      telegram = tool "telegram";
      # The same builds as Hermes' (hermes.nix), so Nix builds each once.
      observe = tool "observe";
      netbird = tool "netbird";
      # Tavily's search and page reading.
      web = tool "web";

      # nabu's models through llama-swap (CosmosModels policy).
      models = "http://nabu.netbird.cloud:8080/v1";

      # pi 1.10 (2026-12-11): nixpkgs has 1.8, without the MCP client and decision models this setup uses. The
      # same build as nixpkgs', at the release tag; the model catalogue comes from pi-ai's npm package of the same
      # version, as nixpkgs' comment explains.
      piPackage = pkgs.pi-coding-agent.overrideAttrs (
        final: _: {
          version = "1.10.0";
          src = pkgs.fetchFromGitHub {
            owner = "earendil-works";
            repo = "pi";
            tag = "v${final.version}";
            hash = "sha256-ip/MzyjVi29f2MoYCYYPIN3UpeUmAElD2U7D/h5A6KE=";
          };
          npmDepsHash = "sha256-Y9cQ9Ow4hC/nY7fxpDziEPU3BNVZXsWXYHvYQGI7X30=";
          npmDeps = pkgs.fetchNpmDeps {
            inherit (final) src;
            name = "pi-coding-agent-${final.version}-npm-deps";
            hash = final.npmDepsHash;
          };
          modelData = pkgs.fetchurl {
            url = "https://registry.npmjs.org/@earendil-works/pi-ai/-/pi-ai-${final.version}.tgz";
            hash = "sha256-9CBEAIPUAZ6VfrqoytZ9gYc8ZmIy8Ii5vE3UrlWNfBE=";
          };
        }
      );
      # Offline: the version is Nix's to change, and the models are nabu's, so pi has no reason to call pi.dev.
      pi = pkgs.writeShellScriptBin "pi" ''
        export PI_OFFLINE=1
        exec ${lib.getExe' piPackage "pi"} "$@"
      '';

      agentDir = "${stateDir}/.pi/agent";
      piSettings = {
        defaultProvider = "nabu";
        defaultModel = "main";
        # Main's template takes off, low, high and xhigh; high, as for Hermes (hermes.nix says why not xhigh).
        defaultThinkingLevel = "high";
        # Codemode has the model write scripts that call tools; a 35B model does better calling them itself, and
        # the shell guard is sure to see every shell command. The llama.cpp router extension is for a local
        # llama-server; nabu's is behind llama-swap.
        extensions = [
          "-builtin:codemode"
          "-builtin:llama.cpp"
        ];
        defaultProjectTrust = "never";
      };
      piModels.providers.nabu = {
        name = "nabu";
        baseUrl = models;
        api = "openai-completions";
        # llama-swap asks for no key, but a provider needs one to be offered.
        apiKey = "local";
        compat = {
          supportsDeveloperRole = false;
          supportsStore = false;
          maxTokensField = "max_tokens";
          # Qwen's template takes a system message only first.
          supportsMidConvoSystemMessages = false;
        };
        models = [
          {
            # Qwen4 35B in Radiance on the 7900 XT (modules/hosts/nabu/llm.nix), pictures included. A request may
            # reach 262K, but the cache behind all of them holds about one conversation that long, so 131K, as Hermes.
            id = "main";
            name = "Qwen4 35B (nabu)";
            reasoning = true;
            # Its template rejects medium (a 400): the levels between map onto the ones it takes.
            thinkingLevelMap = {
              off = "none";
              minimal = "low";
              low = "low";
              medium = "high";
              high = "high";
              xhigh = "xhigh";
            };
            input = [
              "text"
              "image"
            ];
            contextWindow = 131072;
            maxTokens = 32768;
            cost = {
              input = 0;
              output = 0;
              cacheRead = 0;
              cacheWrite = 0;
            };
          }
        ];
      };
      # Its tools. The ones it needs on every problem are declared to the model; the rest it finds with tool_search
      # when needed, which keeps the prompt short for a local model.
      piMcp.mcpServers = {
        hosts = {
          command = lib.getExe pkgs.socat;
          args = [
            "STDIO"
            "UNIX-CONNECT:/run/pi-hosts/hosts.sock"
          ];
          exposure = "direct";
          # A root command waits up to 6 minutes for its host, and approval up to 10 for the owner.
          timeout = 700;
        };
        incidents = {
          command = lib.getExe incidents;
          args = [
            "--database"
            "host=/run/postgresql dbname=${incidentsDb}"
            "--memory"
            "http://127.0.0.1:8095/mcp"
          ];
          exposure = "direct";
        };
        observe = {
          command = lib.getExe observe;
          exposure = "direct";
        };
        memory = {
          url = "http://127.0.0.1:8095/mcp";
          exposure = "direct";
        };
        grafana = {
          command = lib.getExe pkgs.mcp-grafana;
          args = [
            "--disable-write"
            "--disable-admin"
          ];
          env = {
            GRAFANA_URL = "https://grafana.gatica.one";
            GRAFANA_SERVICE_ACCOUNT_TOKEN_FILE = config.sops.secrets.pi-grafana-token.path;
          };
          exposure = "deferred";
        };
        netbird = {
          command = lib.getExe netbird;
          args = [
            "--token-file"
            config.sops.secrets.pi-netbird-token.path
            "--declared"
            "${pkgs.writeText "netbird-declared.json" netbirdDeclared}"
          ];
          exposure = "deferred";
        };
        nixos = {
          command = lib.getExe pkgs.mcp-nixos;
          exposure = "deferred";
        };
        context7 = {
          command = lib.getExe pkgs.context7-mcp;
          exposure = "deferred";
        };
        web = {
          command = lib.getExe web;
          args = [
            "--key-file"
            config.sops.secrets.pi-tavily-key.path
          ];
          exposure = "deferred";
        };
      };
      piFiles = {
        "settings.json" = pkgs.writeText "pi-settings.json" (builtins.toJSON piSettings);
        "models.json" = pkgs.writeText "pi-models.json" (builtins.toJSON piModels);
        "mcp.json" = pkgs.writeText "pi-mcp.json" (builtins.toJSON piMcp);
        "AGENTS.md" = ./pi-agent/AGENTS.md;
        "extensions/shell-guard.ts" = ./pi-agent/extensions/shell-guard.ts;
      };

      # The always-running agent (pi-agent/src), on Pi Durable: its conversations, model turns and tool calls are
      # stored as they happen, so a restart picks up where it stopped. Built from its package-lock.
      agentPackage = pkgs.buildNpmPackage {
        pname = "pi-agent";
        version = "0.1.0";
        src = lib.fileset.toSource {
          root = ./pi-agent;
          fileset = lib.fileset.unions [
            ./pi-agent/package.json
            ./pi-agent/package-lock.json
            ./pi-agent/tsconfig.json
            ./pi-agent/src
          ];
        };
        npmDepsHash = "sha256-UScBr/TNzUic2j0UMD+0gIx/TSVw6kfOeeod3jJDNwU=";
        nativeBuildInputs = [ pkgs.makeWrapper ];
        installPhase = ''
          runHook preInstall
          mkdir -p $out/lib/pi-agent $out/bin
          cp -r dist node_modules package.json $out/lib/pi-agent/
          makeWrapper ${lib.getExe pkgs.nodejs} $out/bin/pi-agent --add-flags $out/lib/pi-agent/dist/main.js
          runHook postInstall
        '';
        meta.mainProgram = "pi-agent";
      };
      # What each tool server is for, one line in the agent's prompt.
      serverPurpose = {
        hosts = "Every host: checks, files, commands and fixes, with the approval ladder";
        incidents = "The incident log: open, record steps, close, search past incidents";
        observe = "Metrics, alerts and logs for every host";
        memory = "What the agent and the owner have learned";
        grafana = "Grafana: dashboards, queries, alert rules (read-only)";
        netbird = "NetBird: peers, groups and policies, and drift from the repository (read-only)";
        nixos = "NixOS packages and options";
        context7 = "Library and tool documentation";
        web = "Web search and page reading (Tavily)";
      };
      agentConfig = {
        dataDir = "${stateDir}/agent";
        workspace = stateDir;
        instructionsFile = "${./pi-agent/AGENTS.md}";
        models = {
          baseUrl = models;
          default = "main";
          thinkingLevel = piSettings.defaultThinkingLevel;
          list = map (m: {
            inherit (m)
              id
              name
              contextWindow
              maxTokens
              reasoning
              ;
            images = lib.elem "image" m.input;
          }) piModels.providers.nabu.models;
        };
        approval = {
          url = "${models}/chat/completions";
          model = "approval";
          timeoutMs = 60000;
        };
        telegram = "/run/pi-telegram/send.sock";
        # Hermes once spent 80 minutes in one loop (hermes-coding-plan); a run stops after this many tool rounds and
        # says so on Telegram.
        maxTurns = 60;
        # The CLI's servers, the same programs and arguments. Of memory's tools the model gets the ones Hermes' does
        # (memory.ts); recall before a message, the core items and storing exchanges are the agent's own code.
        mcpServers =
          lib.recursiveUpdate
            (lib.mapAttrs (
              name: server:
              removeAttrs server [
                "exposure"
                "timeout"
              ]
              // {
                description = serverPurpose.${name};
                deferred = server.exposure == "deferred";
              }
            ) piMcp.mcpServers)
            {
              memory.tools = [
                "recall"
                "get"
                "list"
                "remember"
                "update"
                "retract"
                "stale_threads"
                "changes"
                "undo_change"
              ];
            };
      };
      agentConfigFile = pkgs.writeText "pi-agent.json" (builtins.toJSON agentConfig);

      hostsArgs = [
        (lib.getExe hosts)
        "--database"
        "host=/run/postgresql dbname=${hostsDb}"
        "--incidents"
        "host=/run/postgresql dbname=${incidentsDb}"
        "--reader"
        "grafana"
        "--approver"
        owner
        "--approver"
        "pi-telegram"
      ]
      ++ lib.concatMap (host: [
        "--host"
        host
      ]) hostNames;

      hardening = {
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };

      # The owner's answer to a request: `pi-approve` lists those waiting, `pi-approve 12` shows one and approves it
      # after a yes, `pi-approve 12 deny` refuses it. It goes through decide() as the owner's own login, which the
      # agent can't use.
      pi-approve = pkgs.writeShellApplication {
        name = "pi-approve";
        text = ''
          db=(${psql} -X -q -h /run/postgresql -d ${hostsDb})
          case "''${1:-}" in
            "" | list)
              "''${db[@]}" -c "SELECT id AS \"#\", to_char(asked_at, 'MM-DD HH24:MI') AS asked, host, kind, command,
                why, decision AS model FROM approvals WHERE status = 'pending' AND asked_at > now() - interval '24 hours'
                ORDER BY id"
              ;;
            *)
              id=$1
              [[ $id =~ ^[0-9]+$ ]] || { echo "usage: pi-approve [number [deny]]" >&2; exit 2; }
              approve=true
              [[ ''${2:-} == deny ]] && approve=false
              "''${db[@]}" -x -c "SELECT id, host, kind, command, why, decision AS model, incident_id AS incident,
                status FROM approvals WHERE id = $id"
              if [[ $approve == true ]]; then
                read -rp "Approve #$id? [y/N] " answer
                [[ $answer == [yY]* ]] || exit 1
              fi
              "''${db[@]}" -tA -c "SELECT decide($id, $approve)"
              ;;
          esac
        '';
      };
    in
    {
      users.users.pi = {
        isSystemUser = true;
        group = "pi";
        home = stateDir;
        createHome = true;
        description = "The homelab agent (Pi)";
        # The owner signs in to use the CLI (pi-lugh on a desktop), with the key they sign in with everywhere.
        shell = pkgs.bashInteractive;
        openssh.authorizedKeys.keys = config.users.users.twins.openssh.authorizedKeys.keys;
        packages = [
          pi
          pkgs.zellij
          pkgs.git
          pkgs.ripgrep
          pkgs.fd
          pkgs.jq
          pkgs.curl
        ];
      };

      # The secrets its tools read, as pi: the same values Hermes' tools have, in files of their own.
      sops.secrets = {
        pi-grafana-token = {
          sopsFile = ../../secrets/${config.networking.hostName}.yaml;
          key = "grafana-mcp-token";
          owner = "pi";
          mode = "0400";
        };
        pi-netbird-token = {
          sopsFile = ../../secrets/common.yaml;
          key = "netbird-api-token";
          owner = "pi";
          mode = "0400";
        };
        pi-tavily-key = {
          sopsFile = ../../secrets/common.yaml;
          key = "tavily-api-key";
          owner = "pi";
          mode = "0400";
        };
      };

      # pi's configuration, from the repo, written into its agent directory at each switch. Copies rather than links
      # to the store, since pi saves some changes itself (a server switched off in /mcp); the next switch puts the
      # repo's back.
      systemd.services.pi-config = {
        description = "The pi CLI's configuration, from the repo";
        wantedBy = [ "multi-user.target" ];
        restartTriggers = lib.attrValues piFiles;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        # The folders first, as pi's: pi keeps its sessions, sign-ins and logs in them.
        script = ''
          install -d -o pi -g pi -m 0750 ${stateDir}/.pi ${agentDir} ${agentDir}/extensions
        ''
        + lib.concatStrings (
          lib.mapAttrsToList (name: file: ''
            install -o pi -g pi -m 0640 ${file} ${agentDir}/${name}
          '') piFiles
        );
      };
      users.groups.pi = { };

      users.users.pi-hosts = {
        isSystemUser = true;
        group = "pi-hosts";
        description = "The homelab agent's hosts tool (holds the key to pi-diag)";
      };
      users.groups.pi-hosts = { };

      sops.secrets.pi-hosts-ssh-key = {
        sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        owner = "pi-hosts";
        mode = "0400";
      };

      # One database per purpose on lugh's one server. Each tool, Grafana and the owner sign in as their own system
      # users over the local socket (peer), so nobody has a password, and the agent (pi) can't sign in as the hosts
      # tool to approve its own requests.
      services.postgresql = {
        enable = true;
        ensureDatabases = [
          incidentsDb
          hostsDb
        ];
        ensureUsers = [
          { name = "pi"; }
          { name = "pi-hosts"; }
          { name = "pi-telegram"; }
          { name = "grafana"; }
          { name = owner; }
        ];
      };
      # ensureDBOwnership needs a database named like its owner; these are named for what they hold.
      systemd.services.postgresql-setup.script = lib.mkAfter ''
        psql -tAc 'ALTER DATABASE "${incidentsDb}" OWNER TO "pi";'
        psql -tAc 'ALTER DATABASE "${hostsDb}" OWNER TO "pi-hosts";'
      '';

      # The schemas, brought up to date at boot by the tools themselves, with the grants: Grafana reads both, the
      # hosts tool adds steps to incidents, the owner decides approvals. The tools do the same each time they start,
      # but this way both are ready, and checked, before the agent uses them.
      systemd.services.pi-incidents-schema = {
        description = "The homelab agent's incident log: schema and access";
        wantedBy = [ "multi-user.target" ];
        requires = [ "postgresql-setup.service" ];
        after = [ "postgresql-setup.service" ];
        serviceConfig = hardening // {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "pi";
          Group = "pi";
          ExecStart = lib.escapeShellArgs [
            (lib.getExe incidents)
            "--database"
            "host=/run/postgresql dbname=${incidentsDb}"
            "--reader"
            "grafana"
            "--reader"
            "pi-telegram"
            "--writer"
            "pi-hosts"
            "--migrate-only"
          ];
        };
      };
      systemd.services.pi-hosts-schema = {
        description = "The homelab agent's hosts tool: schema and access";
        wantedBy = [ "multi-user.target" ];
        requires = [ "postgresql-setup.service" ];
        after = [ "postgresql-setup.service" ];
        serviceConfig = hardening // {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "pi-hosts";
          Group = "pi-hosts";
          ExecStart = lib.escapeShellArgs (hostsArgs ++ [ "--migrate-only" ]);
        };
      };

      # The hosts tool, one instance per connection on its socket, which only the agent (pi) may open: the agent
      # reaches the hosts through it and can't read the key it holds.
      systemd.sockets.pi-hosts = {
        description = "The homelab agent's hosts tool";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/pi-hosts/hosts.sock" ];
        socketConfig = {
          Accept = true;
          SocketUser = "pi";
          SocketGroup = "pi";
          SocketMode = "0600";
        };
      };
      systemd.services."pi-hosts@" = {
        description = "The homelab agent's hosts tool";
        after = [ "pi-hosts-schema.service" ];
        path = [ pkgs.openssh ];
        serviceConfig = hardening // {
          ExecStart = lib.escapeShellArgs (
            hostsArgs
            ++ [
              "--key"
              config.sops.secrets.pi-hosts-ssh-key.path
            ]
          );
          StandardInput = "socket";
          StandardOutput = "socket";
          StandardError = "journal";
          User = "pi-hosts";
          Group = "pi-hosts";
        };
      };

      environment.systemPackages = [ pi-approve ];

      # The always-running agent, as pi. The owner's messages reach it on its socket, which only the Telegram bridge
      # (and pi) may write to; its answers go out through the bridge's.
      systemd.sockets.pi-agent = {
        description = "The homelab agent's inbox";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/pi-agent/inbox.sock" ];
        socketConfig = {
          SocketUser = "pi";
          SocketGroup = "pi-telegram";
          SocketMode = "0660";
        };
      };
      systemd.services.pi-agent = {
        description = "The homelab agent";
        wantedBy = [ "multi-user.target" ];
        requires = [ "pi-agent.socket" ];
        after = [
          "network-online.target"
          "pi-incidents-schema.service"
          "pi-config.service"
        ];
        wants = [ "network-online.target" ];
        restartTriggers = [ agentConfigFile ];
        # Its shell: what the CLI has, and what a look around lugh needs.
        path = with pkgs; [
          bash
          coreutils
          findutils
          gnugrep
          gnused
          gawk
          git
          ripgrep
          fd
          jq
          curl
          procps
          iproute2
          systemd
        ];
        serviceConfig = hardening // {
          ExecStart = "${lib.getExe agentPackage} ${agentConfigFile}";
          User = "pi";
          Group = "pi";
          # Its conversations and files, in its home.
          ReadWritePaths = [ stateDir ];
          Restart = "always";
          RestartSec = 10;
          # A shell command it started may outlive a stop; the whole group goes.
          KillMode = "control-group";
        };
      };

      # The Telegram bridge (agent-tools/telegram), the only holder of the bot's token, in the owner's group: a topic
      # per incident, the rest of the requests in an approvals topic, the agent's other messages in a general one.
      # Requests come with Approve and Deny buttons, answered through decide() as its own login; the agent's messages
      # out through its socket (only pi may write to it); the owner's messages in to the agent. Long polling, so
      # nothing listens on the internet. The bot is @Lugh_Hermes_Bot, which the older Hermes never used.
      users.users.pi-telegram = {
        isSystemUser = true;
        group = "pi-telegram";
        description = "The homelab agent's Telegram bridge";
      };
      users.groups.pi-telegram = { };
      sops.secrets = {
        pi-telegram-token = {
          sopsFile = ../../secrets/common.yaml;
          key = "telegram-bot-token";
          owner = "pi-telegram";
          mode = "0400";
          restartUnits = [ "pi-telegram.service" ];
        };
        pi-telegram-owner = {
          sopsFile = ../../secrets/common.yaml;
          key = "telegram-allowed-users";
          owner = "pi-telegram";
          mode = "0400";
          restartUnits = [ "pi-telegram.service" ];
        };
        # Where it talks: the owner's group, as JSON ({"chat": its ID}). The bridge makes its topics there itself
        # (Approvals, Hermes, and one per incident), so the bot is the group's admin with the right to manage topics.
        pi-telegram-chat = {
          sopsFile = ../../secrets/common.yaml;
          owner = "pi-telegram";
          mode = "0400";
          restartUnits = [ "pi-telegram.service" ];
        };
      };
      systemd.sockets.pi-telegram = {
        description = "The homelab agent's messages to the owner";
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/pi-telegram/send.sock" ];
        socketConfig = {
          SocketUser = "pi-telegram";
          SocketGroup = "pi";
          SocketMode = "0660";
        };
      };
      systemd.services.pi-telegram = {
        description = "The homelab agent's Telegram bridge";
        wantedBy = [ "multi-user.target" ];
        requires = [ "pi-telegram.socket" ];
        after = [
          "network-online.target"
          "pi-hosts-schema.service"
        ];
        wants = [ "network-online.target" ];
        serviceConfig = hardening // {
          ExecStart = lib.escapeShellArgs [
            (lib.getExe telegram)
            "--token-file"
            config.sops.secrets.pi-telegram-token.path
            "--owner-file"
            config.sops.secrets.pi-telegram-owner.path
            "--chat-file"
            config.sops.secrets.pi-telegram-chat.path
            "--database"
            "host=/run/postgresql dbname=${hostsDb}"
            "--incidents"
            "host=/run/postgresql dbname=${incidentsDb}"
          ];
          User = "pi-telegram";
          Group = "pi-telegram";
          StateDirectory = "pi-telegram";
          Restart = "always";
          RestartSec = 10;
        };
      };

      monitor.units = [
        "pi-incidents-schema"
        "pi-hosts-schema"
        "pi-config"
        "pi-telegram"
        "pi-agent"
      ];
    };

  # On the owner's desktops: `pi-lugh` opens the agent's CLI on lugh, in a zellij session that outlives the
  # connection (detach with Ctrl-o d; pi-lugh again picks it up).
  flake.modules.nixos.desktop =
    { pkgs, ... }:
    {
      environment.systemPackages = [
        (pkgs.writeShellScriptBin "pi-lugh" ''
          exec ssh -t pi@lugh.netbird.cloud zellij attach --create pi
        '')
      ];
    };
}
