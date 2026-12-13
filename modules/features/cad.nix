# modules/features/cad.nix
# Blender and FreeCAD on brigid for Hermes to model with: Blender for the look of a design, FreeCAD for its exact parts.
# Each app runs with an MCP add-on that takes commands, Python included, over the network; Hermes on lugh drives them
# with the matching MCP servers. brigid is the CAD desk because it stays on (no idle suspend), so a long session can run
# while nobody is there; tenjin travels.
#
# What the agent sends is model-written Python run inside the app, so the apps are started only from their own
# launchers ("Blender (CAD)", "FreeCAD (CAD)"), in a bubblewrap sandbox whose home is ~/CAD: they see that folder, the
# display and the GPU, and nothing else of the home (no SSH keys, 1Password, browser). Their servers exist only while
# the apps are open, and only lugh may reach them: NetBird's CosmosCad policy, and brigid's firewall as well.
{ config, ... }:
let
  inherit (config.cosmos.netbird) peers;
  ports = {
    blender = 9876;
    freecad = 9875;
  };

  # The add-ons and their MCP servers, pinned. BlenderMCP (github:ahujasid/blender-mcp) is the widely used one;
  # freecad-mcp (github:neka-nat/freecad-mcp) was chosen over spkane's robust-mcp (155 tools, too many for the local
  # model) for its small tool set, its token and IP allowlist, and FreeCAD 1.1 support. Read through on 2026-12-12.
  cadPackages =
    pkgs:
    let
      python = pkgs.python3Packages;
      blenderSrc = pkgs.fetchFromGitHub {
        owner = "ahujasid";
        repo = "blender-mcp";
        rev = "7bb410676253997ff174edc08a460f7e49baeeea";
        hash = "sha256-nPrFWiVOWjxC5+sux3ZgHuz5jkWu0QUL1m1gRJt28V8=";
      };
      freecadSrc = pkgs.fetchFromGitHub {
        owner = "neka-nat";
        repo = "freecad-mcp";
        rev = "72ec8af8c2dd44455532c2aed643e93ff9cb7512";
        hash = "sha256-WdQmclRIo+WxQqwe8oonG09Q6fFpVkm7Xy8WBgGGXCc=";
      };
      # BlenderMCP needs mcp 1 (it reaches into FastMCP's internals, gone in mcp 2); nixpkgs has mcp 2. 1.29.0 is
      # the version its own uv.lock pins, from PyPI with that lock's hash.
      mcp1 = python.mcp.overridePythonAttrs (old: {
        # mcp 2 dropped these two; 1.29 still needs them.
        dependencies = old.dependencies ++ [
          python.httpx-sse
          python.pydantic-settings
        ];
        version = "1.29.0";
        src = pkgs.fetchPypi {
          pname = "mcp";
          version = "1.29.0";
          hash = "sha256-UtAfM03hhozDuy1mBJMRJqZ2MfmabF07grpHKQMV7DY=";
        };
        patches = [ ];
        postPatch = "";
        doCheck = false;
        pythonImportsCheck = [ "mcp.server.fastmcp" ];
      });
    in
    {
      blenderAddon = "${blenderSrc}/addon.py";
      freecadAddon = "${freecadSrc}/addon/FreeCADMCP";

      blenderMcp = python.buildPythonApplication {
        pname = "mcp-for-blender";
        version = "2.5.2";
        pyproject = true;
        src = blenderSrc;
        # The server reads the images Blender renders (look, viewport screenshots) from its own disk, at a path on
        # its own machine: with Hermes on lugh and Blender on brigid, the file is written on brigid and never found.
        # Patched to have Blender write to its own /tmp (which its sandbox has) and send the bytes back over the
        # connection.
        patches = [ ./cad/blender-mcp-remote-files.patch ];
        build-system = [ python.setuptools ];
        dependencies = [
          mcp1
          python.httpx
        ];
        meta.mainProgram = "mcp-for-blender";
      };

      freecadMcp = python.buildPythonApplication {
        pname = "freecad-mcp";
        version = "0.1.33";
        pyproject = true;
        src = freecadSrc;
        build-system = [ python.hatchling ];
        dependencies = with python; [
          anyio
          certifi
          mcp
          pyjwt
          pydantic
          validators
        ];
        # Its floors are security releases newer than nixpkgs' in places; nixpkgs carries its own fixes.
        pythonRelaxDeps = true;
        meta.mainProgram = "freecad-mcp";
      };
    };
in
{
  cosmos.netbird = {
    groups.CosmosCad = {
      members = [ "brigid" ];
      description = "the CAD desk (brigid): Blender and FreeCAD for Hermes to model with";
    };
    policies.CosmosCad = {
      from = [ "CosmosInfra" ];
      to = [ "CosmosCad" ];
      protocol = "tcp";
      ports = map toString [
        ports.freecad
        ports.blender
      ];
      why = "Hermes on lugh drives Blender and FreeCAD on brigid (cad.nix), while their sandboxed launchers have them open";
    };
  };

  flake.modules.nixos.cad =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cad = cadPackages pkgs;
      blender = pkgs.blender;
      freecad = pkgs.freecad;
      versionDir = sep: v: "${lib.versions.major v}${sep}${lib.versions.minor v}";

      # Enables the add-on and lets it listen on brigid's NetBird address; it starts its server on its own (its
      # auto-start, on by default) half a second after it registers, by which time these are set.
      blenderStartup = pkgs.writeText "blender-cad-startup.py" ''
        import bpy
        bpy.ops.preferences.addon_enable(module="blendermcp")
        prefs = bpy.context.preferences.addons["blendermcp"].preferences
        prefs.bind_address = "${peers.brigid.ip}"
        prefs.allow_remote_connections = True
      '';

      launcher = pkgs.writeShellApplication {
        name = "cad-sandbox";
        runtimeInputs = [
          pkgs.bubblewrap
          pkgs.jq
          pkgs.coreutils
        ];
        text = ''
          app=$1
          shift
          cad="$HOME/CAD"
          mkdir -p "$cad/Projects"
          case "$app" in
            blender)
              addons="$cad/.config/blender/${versionDir "." blender.version}/scripts/addons"
              mkdir -p "$addons"
              ln -sfn ${cad.blenderAddon} "$addons/blendermcp.py"
              cmd=(${lib.getExe blender} --python ${blenderStartup})
              ;;
            freecad)
              data="$cad/.local/share/FreeCAD/v${versionDir "-" freecad.version}"
              mkdir -p "$data/Mod"
              ln -sfn ${cad.freecadAddon} "$data/Mod/FreeCADMCP"
              # Written on every start, so nothing run inside can widen it for the next session. FreeCAD listens on
              # every address when remote access is on; the allowlist, the token, NetBird and the firewall narrow it.
              umask 077
              jq -n --rawfile token ${config.sops.secrets.freecad-mcp-token.path} '{
                remote_enabled: true,
                allowed_ips: "${peers.lugh.ip}",
                auto_start_rpc: true,
                auth_token: ($token | rtrimstr("\n")),
                restricted_mode: false,
                project_roots: ["'"$HOME"'/Projects"]
              }' > "$data/freecad_mcp_settings.json"
              cmd=(${lib.getExe' freecad "FreeCAD"})
              ;;
            *)
              echo "usage: cad-sandbox blender|freecad" >&2
              exit 1
              ;;
          esac

          runtime=''${XDG_RUNTIME_DIR:?}
          display=()
          if [ -n "''${WAYLAND_DISPLAY:-}" ]; then
            display+=(--ro-bind "$runtime/$WAYLAND_DISPLAY" "$runtime/$WAYLAND_DISPLAY")
          fi
          # X11 through xwayland-satellite, for anything that falls back to it.
          if [ -d /tmp/.X11-unix ]; then
            display+=(--ro-bind /tmp/.X11-unix /tmp/.X11-unix)
          fi

          # The network stays shared: the add-ons serve over it. /etc holds no secrets (sops writes to /run/secrets,
          # which isn't bound).
          exec bwrap \
            --ro-bind /nix /nix \
            --ro-bind /etc /etc \
            --ro-bind /run/current-system /run/current-system \
            --ro-bind /run/opengl-driver /run/opengl-driver \
            --ro-bind /sys /sys \
            --proc /proc \
            --dev /dev \
            --dev-bind /dev/dri /dev/dri \
            --tmpfs /tmp \
            --dir "$runtime" \
            --chmod 0700 "$runtime" \
            "''${display[@]}" \
            --bind "$cad" "$HOME" \
            --chdir "$HOME/Projects" \
            --unshare-pid \
            --unshare-ipc \
            --new-session \
            --die-with-parent \
            "''${cmd[@]}" "$@"
        '';
      };
    in
    {
      sops.secrets.freecad-mcp-token = {
        sopsFile = ../../secrets/brigid.yaml;
        owner = "twins";
        mode = "0400";
      };

      environment.systemPackages = [ launcher ];

      home-manager.sharedModules = [
        {
          xdg.desktopEntries = {
            blender-cad = {
              name = "Blender (CAD)";
              comment = "Blender in the CAD sandbox (~/CAD), open to Hermes";
              exec = "cad-sandbox blender";
              icon = "blender";
              categories = [ "Graphics" ];
            };
            freecad-cad = {
              name = "FreeCAD (CAD)";
              comment = "FreeCAD in the CAD sandbox (~/CAD), open to Hermes";
              exec = "cad-sandbox freecad";
              icon = "org.freecad.FreeCAD";
              categories = [ "Graphics" ];
            };
          };
        }
      ];

      # NetBird's policy is what decides (base/netbird.nix); this holds if its firewall handling is ever off.
      networking.firewall.extraCommands = lib.concatMapStrings (port: ''
        iptables -A nixos-fw -i nb-wt0 -s ${peers.lugh.ip} -p tcp --dport ${toString port} -j nixos-fw-accept
      '') (builtins.attrValues ports);
    };

  # Hermes' side, on lugh: the two MCP servers, pointed at brigid.
  flake.modules.nixos.hermes =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cad = cadPackages pkgs;
    in
    {
      sops.secrets.freecad-mcp-token-hermes = {
        sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        key = "freecad-mcp-token";
        owner = "hermes";
        mode = "0400";
      };

      services.hermes-agent = {
        # Blender: shapes, materials and renders for the look, through code it runs, with viewport screenshots to
        # check the result. Its own add-on telemetry is opt-in (off); the server's anonymous usage record is turned off
        # here. Poly Haven's free assets stay; the paid generators are left out.
        mcpServers.blender = {
          command = lib.getExe cad.blenderMcp;
          env = {
            BLENDER_HOST = peers.brigid.ip;
            BLENDER_PORT = toString ports.blender;
            DISABLE_TELEMETRY = "true";
          };
          # The paid generators (Hyper3D, World Labs, fal) need accounts, and trajectory feedback only feeds the
          # author's opt-in data collection.
          tools.exclude = [
            "generate_3d"
            "generate_gaussian_world"
            "generate_image"
            "generate_video"
            "record_trajectory_feedback"
          ];
        };
        # FreeCAD: exact parts, through its objects and Python, with view screenshots. Its headless mode would run
        # FreeCAD here on lugh, where there is none, so that tool is left out.
        mcpServers.freecad = {
          command = toString (
            pkgs.writeShellScript "freecad-mcp" ''
              FREECAD_MCP_TOKEN=$(cat ${config.sops.secrets.freecad-mcp-token-hermes.path}) \
                exec ${lib.getExe cad.freecadMcp} --host ${peers.brigid.ip}
            ''
          );
          tools.exclude = [ "execute_code_headless" ];
        };
      };
    };
}
