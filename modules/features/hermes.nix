# modules/features/hermes.nix
# Lugh imports this once. The modules under hermes/ contribute to the same NixOS module.
{
  config,
  inputs,
  ...
}:
let
  domain = "gatica.one";
  publicUrl = config.cosmos.hermesUrl;
  port = config.cosmos.hermesPort;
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
      # Pocket ID's "Hermes" client (identity.nix; made through its API, cosmos group only, callback
      # https://hermes.gatica.one/auth/callback). The username and password still sign in when Pocket ID can't.
      oidcClientId = "c32ad4e2-65da-445d-8efc-44f8bec9384f";
      designsDir = "${cfg.stateDir}/designs";
      forgejoTokenDir = "/var/lib/hermes-forgejo";
      hermesHome = "${cfg.stateDir}/.hermes";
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
    in
    {
      imports = [ inputs.hermes-agent.nixosModules.default ];
      _module.args.hermesPaths = {
        inherit
          hermesHome
          codeHome
          codeProfile
          cosmosClone
          designsDir
          forgejoTokenDir
          ;
      };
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
        # (hermes/forgejo.nix), not a secret here.
        grafana-mcp-token = {
          sopsFile = ../../secrets/${config.networking.hostName}.yaml;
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
        "d ${forgejoTokenDir} 2750 ${config.services.forgejo.user} hermes - -"
        "d ${hermesHome} 2750 hermes hermes - -"
        # Design subagents' mock-ups and screenshots.
        "d ${designsDir} 2750 hermes hermes - -"
      ];
      # Conversations start with memory's core block, so Hermes waits for the memory service.
      systemd.services = {
        # The forgejo MCP server reads Hermes' Forgejo token as it starts.
        hermes-agent = {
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
      };
      services.hermes-agent = {
        enable = true;
        addToSystemPackages = true;

        # The flake builds Hermes without a version, so it calls itself 0.0.0, and plugins that ask for a minimum
        # Hermes (VCC, plan mode) are skipped. This is the release the pinned commit builds on:
        # `git describe --tags --match 'v[0-9]*' <rev>` in Hermes' repo. Update it with the flake input.
        package = options.services.hermes-agent.package.default.override (old: {
          version = "1.0.8";
          # Hermes constructs MemoryManager before loading our provider, with an eight-second default
          # and no settings key. Give its ten-second recall request time to finish, even on the first turn.
          uv2nix = lib.recursiveUpdate old.uv2nix {
            lib.workspace.loadWorkspace =
              args:
              let
                workspace = old.uv2nix.lib.workspace.loadWorkspace args;
              in
              workspace
              // {
                mkPyprojectOverlay =
                  opts:
                  lib.composeExtensions (workspace.mkPyprojectOverlay opts) (
                    _: prev: {
                      hermes-agent = prev.hermes-agent.overrideAttrs (attrs: {
                        postPatch = (attrs.postPatch or "") + ''
                          substituteInPlace agent/memory_manager.py \
                            --replace-fail '_EXTERNAL_PREFETCH_TIMEOUT_S = 8.0' '_EXTERNAL_PREFETCH_TIMEOUT_S = 15.0'
                        '';
                      });
                    }
                  );
              };
          };
        });

        # The dashboard (with everything Hermes Desktop and the phone app use), on loopback behind nginx.
        # dashboard.public_url below makes Hermes trust that name and ask for sign-in.
        backend = {
          mode = "dashboard";
          host = "127.0.0.1";
          inherit port;
          sessionTokenFile = config.sops.secrets.hermes-desktop-token.path;
        };

        environment = {
          # Signed in once as the hermes user, in a terminal (it prints a Google link and reads the code back):
          # sudo -u hermes -H agy -p hello. The login stays in /var/lib/hermes/.gemini.
          COSMOS_AGY_COMMAND = lib.getExe pkgs.antigravity-cli;
          # High rather than xhigh: about a minute a review, and it found everything planted in a test panel.
          COSMOS_DESIGN_REVIEW_MODEL = "gemini-4-neon-high";
        };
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
          # The design reviewer's CLI, here so the hermes user can sign it in.
          pkgs.antigravity-cli
        ];

        # Who Hermes is here: identity and voice only, as Hermes' docs ask. How to work (tools, vaults, research) is
        # AGENTS.md in its working directory, which Hermes loads into every chat as project context. The repo owns both;
        # Hermes' own notes go in its skills and memory.
        hermesHomeFiles."SOUL.md" = ./hermes/SOUL.md;
        workingDirectory = "/var/lib/hermes/workspace";
        documents."AGENTS.md" = ./hermes/AGENTS.md;

        settings = {
          # The decision model approves clearly safe commands, so work can run without the owner (in a background
          # delegation, an unapproved command is blocked rather than asked). Anything it denies or is unsure about asks.
          approvals.mode = "smart";
          web.backend = "tavily";
          # Hermes' own Chromium download can't run on NixOS.
          browser.executable_path = lib.getExe pkgs.chromium;

          dashboard.public_url = publicUrl;
        };
      };
    };
}
