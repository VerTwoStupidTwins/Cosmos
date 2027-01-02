# modules/features/pi.nix
# Roam stays on loopback behind the private site and the separate browser gateway.
{ config, lib, ... }:
let
  nabu = config.cosmos.netbird.peers.nabu.ip;
  package =
    pkgs:
    let
      # Roam requires 26.15.1. The flake pins 26.15.0, so use the official Linux x64 binary at runtime.
      runtime = pkgs.stdenv.mkDerivation {
        pname = "pi-node";
        version = "26.15.1";
        src = pkgs.fetchurl {
          url = "https://nodejs.org/dist/v26.15.1/node-v26.15.1-linux-x64.tar.xz";
          hash = "sha256-OC5/iklsJC/PogY9I9eQTLWwYppssFniZUjwR1EeQa4=";
        };
        nativeBuildInputs = [ pkgs.autoPatchelfHook ];
        buildInputs = [ pkgs.stdenv.cc.cc.lib ];
        dontBuild = true;
        installPhase = "install -Dm755 bin/node $out/bin/node";
      };
    in
    pkgs.buildNpmPackage {
      pname = "pi-roam";
      version = "1.11.0";
      nodejs = pkgs.nodejs_26;
      # The upstream npm release includes the compiled server and its built-in plugins.
      src = ./pi;
      npmDepsHash = "sha256-kZdRFeCDC4eW0zsIgJr0rhDn70VqXF2bne0rVLOhQr0=";
      npmFlags = [ "--ignore-scripts" ];
      dontNpmBuild = true;
      nativeBuildInputs = [ pkgs.makeWrapper ];
      installPhase = ''
        runHook preInstall
        mkdir -p "$out/lib" "$out/bin"
        cp -r node_modules "$out/lib/"
        # Roam 1.11 only offers one plugin tile beside Coding, occupied by the tour.
        # Add the registered library to the returning home without changing onboarding.
        ${pkgs.patch}/bin/patch -d "$out/lib/node_modules/@earendil-works/pi-roam/plugins/home" -p1 < ${./pi-home.patch}
        # Paired sessions need a hard deadline in Roam's token and link checks.
        ${pkgs.patch}/bin/patch -d "$out/lib/node_modules/@earendil-works/pi-roam/plugins/sign-in" -p1 < ${./pi-browser-expiry.patch}
        # The image grid needs the transcript's private viewer and session context.
        # Reuse its existing references so older calls render without another copy.
        substituteInPlace "$out/lib/node_modules/@earendil-works/pi-roam/plugins/transcript/web.tsx" \
          --replace-fail 'import { WorkingMarkView }' 'import { Images } from "./rows/images.tsx";
        import { WorkingMarkView }' \
          --replace-fail 'toolCard(self, CODEMODE_TOOL,' 'toolCard(self, "cosmos_image", {
          hasResult: call => call.status === "done" && call.images.length > 0,
          result: ({call}) => <Images images={call.images} />,
        });
        toolCard(self, CODEMODE_TOOL,'
        makeWrapper ${runtime}/bin/node "$out/bin/pi-roam" \
          --prefix PATH : ${runtime}/bin \
          --add-flags "$out/lib/node_modules/@earendil-works/pi-roam/dist/pi-roam.js"
        runHook postInstall
      '';
      meta.mainProgram = "pi-roam";
    };
  models = {
    providers.nabu = {
      baseUrl = "http://${nabu}:8080/v1";
      api = "openai-completions";
      apiKey = "local";
      models = [
        {
          id = "main";
          name = "Hermes (Nabu main)";
          reasoning = true;
          input = [
            "text"
            "image"
          ];
          contextWindow = 262144;
          maxTokens = 16384;
        }
      ];
    };
  };
  memoryPython =
    pkgs:
    pkgs.python3.withPackages (ps: [
      ps.mcp
      ps.httpx2
    ]);
  executionCheck =
    pkgs:
    pkgs.runCommand "pi-execution-test" { } ''
      export HOME="$TMPDIR"
      ln -s ${package pkgs}/lib/node_modules node_modules
      cp -r ${./pi-hermes} pi-hermes
      cp ${./pi-execution-test.mjs} test.mjs
      ${pkgs.nodejs_26}/bin/node test.mjs
      ${pkgs.python3}/bin/python3 -I ${./pi-astra-test.py} ${./pi-astra.py} ${pkgs.coreutils}/bin/cat
      touch "$out"
    '';
  modelFile = pkgs: pkgs.writeText "models.json" (builtins.toJSON models);
in
{
  _module.args.piRoamPackage = package;
  perSystem = { pkgs, ... }: {
    packages.pi-roam = package pkgs;
    checks.pi-execution = executionCheck pkgs;
    checks.pi-memory = pkgs.runCommand "pi-memory-test" { } ''
      ${memoryPython pkgs}/bin/python3 -I ${./pi-memory/test.py} ${./pi-memory/recall.py}
      touch "$out"
    '';
    packages.pi-models = modelFile pkgs;
    checks.pi-roam = pkgs.runCommand "pi-roam-version" { } ''
      test "$(${lib.getExe (package pkgs)} --version)" = "${(package pkgs).version}"
      touch "$out"
    '';
    # Roam validates the owners of parent directories. The Nix build sandbox maps root to nobody.
    packages.pi-smoke = pkgs.writeShellApplication {
      name = "pi-smoke";
      runtimeInputs = [
        pkgs.nginx
        ((package pkgs).overrideAttrs {
          # Exercise the deadline with an open socket in the disposable server.
          postInstall = ''
            substituteInPlace "$out/lib/node_modules/@earendil-works/pi-roam/plugins/sign-in/sign-ins.ts" \
              --replace-fail 'const BROWSER_MS = 8 * 60 * 60_000;' 'const BROWSER_MS = 4000;'
          '';
        })
        pkgs.curl
        pkgs.coreutils
        pkgs.gnugrep
      ];
      text = ''
        test -e ${executionCheck pkgs}
        dir=$(mktemp -d)
        export HOME="$dir" XDG_CONFIG_HOME="$dir/.config" XDG_STATE_HOME="$dir/state" XDG_DATA_HOME="$dir/data" XDG_CACHE_HOME="$dir/cache"
        cd "$dir"
        mkdir -p .config/pi/server/hermes/plugins
        cp -rL ${./pi-hermes} .config/pi/server/hermes/plugins/cosmos.hermes
        chmod -R u+w .config/pi/server/hermes/plugins/cosmos.hermes
        ${pkgs.gnused}/bin/sed -i "s/127.0.0.1:4180/127.0.0.1:18871/" .config/pi/server/hermes/plugins/cosmos.hermes/pocket-id.ts
        ln -s ${modelFile pkgs} .config/pi/server/hermes/models.json
        pi-roam server --pi hermes --port 18799 >server.log 2>errors &
        pid=$!
        cat > nginx.conf <<'NGINX'
        daemon off;
        pid nginx.pid;
        error_log stderr;
        events {}
        http {
          access_log off;
          ${builtins.replaceStrings [ "@address@" "@port@" ] [ "127.0.0.1:18872" "18799" ] (
            builtins.readFile ../hosts/lugh/hermes-browser.conf
          )}
        }
        NGINX
        nginx -p "$dir/" -e stderr -c "$dir/nginx.conf" &
        gateway=$!
        cleanup() {
          kill "$gateway" 2>/dev/null || true
          wait "$gateway" || true
          kill "$pid" 2>/dev/null || true
          wait "$pid" || true
          cd /
          rm -rf -- "$dir"
        }
        trap cleanup EXIT
        for _ in $(seq 1 90); do
          kill -0 "$pid" || { cat errors; exit 1; }
          if curl -fs --max-time 2 http://127.0.0.1:18799/ -o page; then break; fi
          sleep 1
        done
        kill -0 "$gateway"
        test -s page
        pi-roam plugin list --pi hermes | grep -E "cosmos[.]hermes +on"
        curl -fsS -H "Host: hermes.gatica.one" http://127.0.0.1:18799/favicon.ico -o /dev/null
        test "$(curl -sS -o /dev/null -w "%{http_code}" -H "Host: unknown.invalid" http://127.0.0.1:18799/)" = 403
        pi-roam config check --pi hermes >report
        grep -Eq "/providers/nabu +applied" report
        pi-roam --pi hermes >owner-url.txt
        grep -Eq 'http://(localhost|127\.0\.0\.1):18799/' owner-url.txt
        ${pkgs.python3}/bin/python3 -I ${./pi-login-test.py}
        ${pkgs.nodejs_26}/bin/node ${./pi-awareness-test.mjs}
        echo "Hermes accepted Nabu, verified owner pairing, Pocket ID sign-in, profiles and WebSocket access."
      '';
    };
  };
  flake.modules.nixos.pi-roam =
    {
      config,
      pkgs,
      lib,
      ...
    }:
    let
      roam = package pkgs;
      home = "/var/lib/pi-roam";
      # Reuse the subscription client, with a separate login and refresh lock.
      planner = pkgs.runCommand "hermes-astra-client" { } ''
        mkdir -p "$out"
        ln -s ${roam}/lib/node_modules "$out/node_modules"
        substitute ${./knowledge-wiki/astra.mjs} "$out/astra.mjs" \
          --replace-fail 'Hermes book reader' 'Hermes coding planner'
      '';
      ask = pkgs.writeShellScript "hermes-plan" ''
        cd /var/lib/hermes-astra || exit 1
        exec ${pkgs.util-linux}/bin/flock -w 10 .auth-lock ${pkgs.nodejs_26}/bin/node ${planner}/astra.mjs "$@"
      '';
    in
    {
      # Roam can reach Nabu and the planner socket. Only the planner needs Internet access.
      users.groups.hermes-astra = { };
      users.users.hermes-astra = {
        isSystemUser = true;
        group = "hermes-astra";
        home = "/var/lib/hermes-astra";
      };
      systemd.tmpfiles.rules = [ "d /var/lib/hermes-astra 0700 hermes-astra hermes-astra -" ];
      backup.exclude = [ "/var/lib/hermes-astra" ];
      systemd.sockets.hermes-astra =
        lib.mkIf (config.systemd.services.pi-roam.environment.HERMES_TOOL_MODE == "audit")
          {
            wantedBy = [ "sockets.target" ];
            listenStreams = [ "/run/hermes-astra.sock" ];
            socketConfig = {
              Accept = true;
              SocketMode = "0660";
              SocketGroup = "pi-roam";
              MaxConnections = 2;
              RemoveOnStop = true;
            };
          };
      systemd.services."hermes-astra@" = {
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 -I ${./pi-astra.py} ${ask}";
          User = "hermes-astra";
          Group = "hermes-astra";
          StandardInput = "socket";
          StandardOutput = "null";
          StandardError = "null";
          StateDirectory = "hermes-astra";
          StateDirectoryMode = "0700";
          UMask = "0077";
          RuntimeMaxSec = 635;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = "";
        };
      };
      users.groups.pi-roam = { };
      users.users.pi-roam = {
        inherit home;
        isSystemUser = true;
        group = "pi-roam";
      };
      environment.systemPackages = [
        roam
        (pkgs.writeShellScriptBin "hermes-astra-login" ''
          exec ${ask} login
        '')
        (pkgs.writeShellScriptBin "pi-memory" ''
          exec ${memoryPython pkgs}/bin/python3 -I ${./pi-memory/recall.py} ${lib.escapeShellArg config.memory.url}
        '')
      ];
      web.sites.hermes = {
        port = 8799;
        monitoredUnits = [ "pi-roam" ];
        listener = "pi-roam";
        websockets = true;
        shared = false;
        sso = true;
        healthPath = "/favicon.ico";
        extraConfig = ''
          proxy_read_timeout 3600s;
          proxy_buffering off;
          client_max_body_size 32M;
        '';
        homepage = {
          name = "Hermes";
          group = "Tools";
          icon = "mdi-robot-outline";
          description = "Private Pi workspace";
          path = "/_pi-roam/sign-in/pocketid/";
        };
      };
      systemd.services.pi-roam = {
        description = "Hermes on Pi Roam";
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        environment.HOME = home;
        # Audit existing sessions before narrowing the available tools on this host.
        environment.HERMES_TOOL_MODE = lib.mkDefault "audit";
        environment.HERMES_MODEL_URL = models.providers.nabu.baseUrl;
        environment.HERMES_MEMORY_URL = config.memory.url;
        preStart = ''
          mkdir -p .config/pi/server/hermes/plugins
          ln -sfn ${./pi-hermes} .config/pi/server/hermes/plugins/cosmos.hermes
          ln -sfn ${modelFile pkgs} .config/pi/server/hermes/models.json
        '';
        serviceConfig = {
          User = "pi-roam";
          Group = "pi-roam";
          StateDirectory = "pi-roam";
          StateDirectoryMode = "0700";
          WorkingDirectory = home;
          UMask = "0077";
          ExecStart = "${lib.getExe roam} server --pi hermes --port 8799";
          # Foreground startup prints a private owner link on stdout. Keep only errors in the journal.
          StandardOutput = "null";
          StandardError = "journal";
          Restart = "on-failure";
          RestartSec = 5;
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          CapabilityBoundingSet = "";
          IPAddressDeny = "any";
          IPAddressAllow = [
            "localhost"
            nabu
          ];
        };
      };
    };
}
