# modules/features/minecraft.nix
{ inputs, ... }:
{
  # A Minecraft server on lugh: Craftoria (NeoForge, CurseForge), at mc.gatica.one:25565 over NetBird only. Family
  # devices join with the players setup key (NetBird group players, policy CosmosPlayers); no whitelist, since nobody
  # else can reach it. Online mode stays on, so every player is a real Minecraft account.
  #
  # Every file of the pack is pinned in minecraft/pack.json: the pack's own zip (configs and scripts) and each mod and
  # resource pack by its CDN link and hash, so nothing needs a CurseForge login, and the matching NeoForge build comes
  # from nix-minecraft. Updating the pack: download the new release's server zip from CurseForge (a few KB, only
  # ServerStarter's config), run minecraft/update-pack.sh on it, switch, then `craftoria-prism` for the game on lugh.
  # The world stays in the data directory.
  #
  # The same files make a ready Prism Launcher instance for the game played on lugh through Wolf (`craftoria-prism`):
  # Prism's own CurseForge import stops at the mods CurseForge keeps from launchers and wants a web browser for them,
  # which Wolf's Prism session doesn't have.
  #
  # Console: `mc-console` (the server's own console, in tmux; Ctrl+b then d leaves it running), or `mc <command>` /
  # plain `mc` for RCON (localhost only), as twins (group minecraft) or root.
  # Nightly at 05:00: players get a warning, the server stops, the whole server directory is archived to
  # /games/minecraft-backups (seven kept), and it starts again.
  flake.modules.nixos.minecraft =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      name = "craftoria";
      unit = "minecraft-server-${name}";
      port = 25565;
      rconPort = 25575;
      dataDir = "/games/minecraft";
      backups = "/games/minecraft-backups";
      # node_exporter's textfile collector reads these.
      metrics = "/var/lib/minecraft-metrics";
      socket = "/run/minecraft/${name}.sock";

      # Written by minecraft/update-pack.sh from the release's server zip.
      pack = lib.importJSON ./minecraft/pack.json;
      packName = "${lib.toLower pack.name}-${pack.version}";
      fetchFile =
        f:
        pkgs.fetchurl {
          name = "cf-${toString f.file}-${lib.strings.sanitizeDerivationName f.name}";
          inherit (f) url sha256;
        };
      ofKind = kind: lib.filter (f: f.kind == kind) pack.files;
      # A folder of links, each under the file's own name.
      linkFiles =
        files:
        lib.concatMapStrings (f: ''
          ln -s ${fetchFile f} "$dir"/${lib.escapeShellArg f.name}
        '') files;

      # The pack's zip: the configs, KubeJS scripts and the few mods that come inside it (overrides/).
      packDir = pkgs.runCommand packName { nativeBuildInputs = [ pkgs.unzip ]; } ''
        unzip -q ${pkgs.fetchurl { inherit (pack.pack) url sha256; }} 'overrides/*'
        mv overrides "$out"
      '';

      # Pre-generates the world before anyone plays: `mc "chunky radius 3000" "chunky start"`.
      chunky = pkgs.fetchurl {
        url = "https://cdn.modrinth.com/data/fALzjamp/versions/LuFhm4eU/Chunky-NeoForge-1.4.23.jar";
        sha512 = "2db769dd723f243a21e1881e7c9f825e9c193da6f2bed454b70cb6fa9e51c57f63fdcf017c0657bbd26f7bba30815413e27c74d3c7be0783390a96ee9baa4bf7";
      };
      # The server leaves off what the pack's own server installer does (its ignoreProject list: shaders, sound and
      # menu mods), and Crash Assistant: it shows a crash window on the player's desktop, and on a server its inner mod
      # isn't loaded and its mixin config can't be found, which stops the server at start
      # ("crash_assistant.mixins.json was invalid", seen with ATM10).
      serverMods = lib.filter (
        f: !(lib.elem f.project pack.serverIgnore) && !(lib.hasPrefix "CrashAssistant-" f.name)
      ) (ofKind "mod");
      mods = pkgs.runCommand "${packName}-server-mods" { } ''
        dir=$out && mkdir "$dir"
        ${linkFiles serverMods}
        ln -s ${packDir}/mods/* "$dir"/
        ln -s ${chunky} "$dir"/Chunky-NeoForge-1.4.23.jar
      '';

      # The whole pack for Prism Launcher: every mod, the resource and shader packs, and the pack's files.
      client = pkgs.runCommand "${packName}-client" { } ''
        mkdir -p "$out"/minecraft/{mods,resourcepacks,shaderpacks}
        dir=$out/minecraft/mods
        ${linkFiles (ofKind "mod")}
        ln -s ${packDir}/mods/* "$dir"/
        dir=$out/minecraft/resourcepacks
        ${linkFiles (ofKind "resourcepack")}
        dir=$out/minecraft/shaderpacks
        ${linkFiles (ofKind "shaderpack")}
        cp ${
          pkgs.writeText "mmc-pack.json" (
            builtins.toJSON {
              formatVersion = 1;
              components = [
                {
                  uid = "net.minecraft";
                  version = pack.minecraft;
                  important = true;
                }
                {
                  uid = "net.neoforged";
                  version = pack.neoforge;
                }
              ];
            }
          )
        } "$out"/mmc-pack.json
      '';
      # Prism inside Wolf's game container, which sees /games/wolf but not the Nix store: the files are copied, not
      # linked. Mods and packs are replaced whole, so an update drops what the pack dropped; the pack's configs and
      # scripts are written over the old ones; saves, options and Prism's own settings stay.
      prismInstances = "${
        config.wolf.stateDir or "/var/lib/wolf"
      }/profile-data/user/Prismlauncher/.local/share/PrismLauncher/instances";
      clientInstall = pkgs.writeShellApplication {
        name = "craftoria-prism";
        runtimeInputs = [ pkgs.coreutils ];
        text = ''
          target="${prismInstances}/${pack.name}"
          echo "Installing ${pack.name} ${pack.version} into $target"
          mkdir -p "$target/minecraft"
          for d in mods resourcepacks shaderpacks; do
            rm -rf "''${target:?}/minecraft/$d"
            cp -rL --no-preserve=mode ${client}/minecraft/$d "$target/minecraft/$d"
          done
          for d in config defaultconfigs kubejs emotes; do
            mkdir -p "$target/minecraft/$d"
            cp -rL --no-preserve=mode ${packDir}/$d/. "$target/minecraft/$d/"
          done
          cp --no-preserve=mode ${client}/mmc-pack.json "$target/mmc-pack.json"
          # Prism keeps its own settings here (Java, playtime): only written the first time. 10 GB, as ATM10 had.
          if [ ! -e "$target/instance.cfg" ]; then
            printf '%s\n' "[General]" "ConfigVersion=1.3" "InstanceType=OneSix" "name=${pack.name}" "iconKey=default" \
              "AutomaticJava=true" "OverrideMemory=true" "MinMemAlloc=10240" "MaxMemAlloc=10240" > "$target/instance.cfg"
          fi
          echo "Done. Restart Prism Launcher if it was open."
        '';
      };

      # RCON from lugh itself; the password comes from the same sops file the server reads.
      rcon = pkgs.writeShellApplication {
        name = "mc";
        runtimeInputs = [ pkgs.mcrcon ];
        text = ''
          # shellcheck disable=SC1091
          . ${config.sops.secrets.minecraft-env.path}
          export MCRCON_HOST=127.0.0.1 MCRCON_PORT=${toString rconPort} MCRCON_PASS="$RCON_PASSWORD"
          # No arguments: an interactive RCON prompt.
          if [ $# -eq 0 ]; then exec mcrcon -t; fi
          exec mcrcon "$@"
        '';
      };
      console = pkgs.writeShellApplication {
        name = "mc-console";
        runtimeInputs = [ pkgs.tmux ];
        text = ''
          echo "Server console: type commands without a slash. Ctrl+b then d leaves it running."
          exec tmux -S ${socket} attach
        '';
      };

      # Writes a metrics file in one step, so the exporter never reads half of one.
      publish = ''
        publish() { # name, contents
          printf '%s\n' "$2" > "${metrics}/.$1.tmp"
          mv "${metrics}/.$1.tmp" "${metrics}/$1.prom"
        }
      '';

      # Every minute: up, TPS and tick time (NeoForge's own measure), players, and the Java process's memory.
      collect = pkgs.writeShellApplication {
        name = "minecraft-metrics";
        runtimeInputs = [
          rcon
          pkgs.procps
          pkgs.gnugrep
          pkgs.gnused
          pkgs.coreutils
        ];
        text = ''
          ${publish}
          up=0 tps=0 mspt=0 online=0 rss=0
          if tpsOut=$(mc -c "neoforge tps" 2>/dev/null) && listOut=$(mc -c "list" 2>/dev/null); then
            up=1
            overall=$(grep -i "overall" <<< "$tpsOut" || true)
            tps=$(grep -oiE "([0-9.]+) TPS|TPS: ?[0-9.]+" <<< "$overall" | grep -oE "[0-9.]+" | head -1 || true)
            mspt=$(grep -oiE "[0-9.]+ ?ms" <<< "$overall" | grep -oE "[0-9.]+" | head -1 || true)
            online=$(grep -oE "[0-9]+" <<< "$listOut" | head -1 || true)
          fi
          if pid=$(pgrep -u minecraft -o java); then
            rss=$(( $(grep VmRSS "/proc/$pid/status" | grep -oE "[0-9]+") * 1024 ))
          fi
          publish minecraft "# HELP minecraft_up Whether the server answers RCON.
          minecraft_up{server=\"${name}\"} $up
          minecraft_tps{server=\"${name}\"} ''${tps:-0}
          minecraft_tick_milliseconds{server=\"${name}\"} ''${mspt:-0}
          minecraft_players_online{server=\"${name}\"} ''${online:-0}
          minecraft_memory_rss_bytes{server=\"${name}\"} $rss
          minecraft_metrics_timestamp_seconds{server=\"${name}\"} $(date +%s)"
        '';
      };

      nightly = pkgs.writeShellApplication {
        name = "minecraft-nightly";
        runtimeInputs = [
          rcon
          pkgs.systemd
          pkgs.gnutar
          pkgs.zstd
          pkgs.findutils
          pkgs.coreutils
        ];
        text = ''
          ${publish}
          say() { mc "say $1" > /dev/null 2>&1 || true; }
          if systemctl is-active --quiet ${unit}; then
            say "Nightly restart and backup in 5 minutes."
            sleep 240
            say "Nightly restart and backup in 1 minute. Find somewhere safe!"
            sleep 60
            # Started again however the backup goes.
            trap 'systemctl start ${unit}' EXIT
            systemctl stop ${unit}
          fi
          archive="${backups}/${name}-$(date +%F).tar.zst"
          tar -C ${dataDir} -I "zstd -T0 -3" --exclude="${name}/logs" --exclude="${name}/crash-reports" \
            -cf "$archive.part" ${name}
          mv "$archive.part" "$archive"
          # The newest also under one fixed name: the nightly backup (backup.nix) takes only that one.
          ln -f "$archive" ${backups}/latest.tar.zst
          find ${backups} -name "${name}-*.tar.zst" -mtime +6 -delete
          publish minecraft-backup "minecraft_backup_last_success_timestamp_seconds{server=\"${name}\"} $(date +%s)
          minecraft_backup_size_bytes{server=\"${name}\"} $(stat -c %s "$archive")"
        '';
      };

      rule = alert: expr: for: summary: {
        inherit alert expr for;
        labels.severity = "warning";
        annotations.summary = summary;
      };
      rules = pkgs.writeText "minecraft-rules.yml" (
        builtins.toJSON {
          groups = [
            {
              name = "minecraft";
              rules = [
                # Longer than the nightly restart takes.
                (rule "MinecraftDown" "minecraft_up == 0" "10m"
                  "The Minecraft server (${pack.name}) isn't answering"
                )
                (rule "MinecraftLagging" "avg_over_time(minecraft_tps[5m]) < 15 and minecraft_up == 1" "10m"
                  "The Minecraft server is lagging: {{ $value | printf \"%.1f\" }} TPS (20 is full speed)"
                )
                # 15 GB of heap plus Java's own memory (ATM10 sat at 18.5 GB idle; Craftoria not measured yet); past this, something is leaking.
                (rule "MinecraftMemoryHigh" "minecraft_memory_rss_bytes > 22 * 1024^3" "15m"
                  "The Minecraft server is using {{ $value | humanize1024 }}B of memory"
                )
                (rule "MinecraftBackupMissing"
                  "time() - minecraft_backup_last_success_timestamp_seconds > 26 * 3600"
                  "30m"
                  "The Minecraft world hasn't been backed up in over a day"
                )
                (rule "MinecraftMetricsStale" "time() - minecraft_metrics_timestamp_seconds > 600" "10m"
                  "The Minecraft metrics haven't updated in 10 minutes"
                )
              ];
            }
          ];
        }
      );
    in
    {
      imports = [ inputs.nix-minecraft.nixosModules.minecraft-servers ];
      nixpkgs.overlays = [ inputs.nix-minecraft.overlay ];

      sops.secrets.minecraft-env = {
        sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        group = "minecraft";
        mode = "0440";
        restartUnits = [ "${unit}.service" ];
      };

      services.minecraft-servers = {
        enable = true;
        # Mojang's EULA (https://aka.ms/MinecraftEULA), accepted by the owner.
        eula = true;
        inherit dataDir;
        environmentFile = config.sops.secrets.minecraft-env.path;

        servers.${name} = {
          enable = true;
          # Java 21, which the pack is built and tested for (nix-minecraft would pick the newest Minecraft accepts).
          package =
            pkgs.neoforgeServers."neoforge-${
              lib.replaceStrings [ "." ] [ "_" ] "${pack.minecraft}-${pack.neoforge}"
            }".override
              {
                jre_headless = pkgs.jdk21_headless;
              };
          # 15 GB, fixed, with generational ZGC: pauses well under a millisecond whatever the heap size, for a little
          # more CPU and memory. From Aikar's set, the flags that aren't about G1: the whole heap claimed at start, no
          # full collections forced by mods, no performance counters written to disk.
          jvmOpts = [
            "-Xms15G"
            "-Xmx15G"
            "-XX:+UseZGC"
            "-XX:+ZGenerational"
            "-XX:+AlwaysPreTouch"
            "-XX:+DisableExplicitGC"
            "-XX:+PerfDisableSharedMem"
          ];

          serverProperties = {
            server-port = port;
            motd = "Cosmos - ${pack.name} ${pack.version}";
            difficulty = "normal";
            gamemode = "survival";
            max-players = 10;
            view-distance = 10;
            simulation-distance = 8;
            pvp = true;
            # Jetpacks, wings and the like would otherwise get players kicked for flying.
            allow-flight = true;
            # FTB Chunks claims protect builds instead.
            spawn-protection = 0;
            white-list = false;
            online-mode = true;
            # Heavy modded ticks (world generation) can pass the default 60 s without the server being stuck.
            max-tick-time = 180000;
            enable-rcon = true;
            "rcon.port" = rconPort;
            "rcon.password" = "@RCON_PASSWORD@";
          };

          operators.TwoStupidTwins = {
            uuid = "02a48572-ebac-4770-9421-c6e748f154e3";
            level = 4;
          };

          # The mods are read-only links into the store; the pack's configs and scripts are copied, since some mods
          # write to theirs (changes made in-game are replaced at the next start).
          symlinks = {
            mods = mods;
          };
          files = {
            config = "${packDir}/config";
            defaultconfigs = "${packDir}/defaultconfigs";
            kubejs = "${packDir}/kubejs";
          };
        };
      };

      # Console access (tmux socket, server files, the RCON password) for the owner.
      users.users.twins.extraGroups = [ "minecraft" ];
      environment.systemPackages = [
        rcon
        console
        clientInstall
      ];

      # Over NetBird only: players and the owner's devices. Plus Podman's bridge, for the game played on lugh itself
      # through Wolf: its Prism Launcher container reaches mc.gatica.one (lugh's NetBird address) from podman0, so
      # without this the firewall drops the join before the server sees it.
      networking.firewall.interfaces = {
        "nb-wt0".allowedTCPPorts = [ port ];
        podman0.allowedTCPPorts = [ port ];
      };

      systemd.tmpfiles.settings.minecraft = {
        ${backups}.d = {
          user = "root";
          group = "minecraft";
          mode = "0750";
        };
        ${metrics}.d = {
          user = "minecraft";
          group = "minecraft";
          mode = "0755";
        };
      };

      systemd.services.minecraft-metrics = {
        description = "Minecraft server metrics for Prometheus";
        after = [ "${unit}.service" ];
        serviceConfig = {
          Type = "oneshot";
          User = "minecraft";
          Group = "minecraft";
          ExecStart = lib.getExe collect;
        };
      };
      systemd.timers.minecraft-metrics = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2m";
          OnUnitActiveSec = "1m";
        };
      };

      systemd.services.minecraft-nightly = {
        description = "Restart the Minecraft server and back up its world";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = lib.getExe nightly;
        };
      };
      systemd.timers.minecraft-nightly = {
        wantedBy = [ "timers.target" ];
        timerConfig.OnCalendar = "*-*-* 05:00:00";
      };

      services.prometheus.exporters.node.extraFlags = [ "--collector.textfile.directory=${metrics}" ];
      services.prometheus.ruleFiles = [ rules ];

      topology.self.services.minecraft = {
        name = "Minecraft";
        info = "mc.gatica.one:${toString port}";
        details.role.text = "${pack.name} (NeoForge), for family over NetBird.";
      };

      monitor = {
        units = [ unit ];
        ports.minecraft = port;
      };
    };
}
