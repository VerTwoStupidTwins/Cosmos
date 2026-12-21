# modules/desktop/wayland.nix
# The pieces every Wayland session here shares: lock, idle, polkit agent, bar, launcher,
# notifications, terminal. The compositor module (niri.nix) imports this; `key` keeps the module
# system from applying it twice if another compositor is ever added. Colours come from theme.nix.
{
  flake.modules.nixos.wayland = {
    key = "cosmos/desktop/wayland";

    imports = [
      (
        { lib, ... }:
        {
          options.desktop.idleSuspend = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Suspend (then hibernate) after 15 minutes idle. Off for a desktop that should stay reachable (remote
              rebuilds, SSH, metrics): its screens power off instead, and it only sleeps when asked to.
            '';
          };
        }
      )
      (
        { pkgs, ... }:
        {
          # swayosd writes the backlight itself: its udev rule hands the brightness files to `video`.
          services.udev.packages = [ pkgs.swayosd ];
          users.users.twins.extraGroups = [ "video" ];
        }
      )
    ];

    programs.hyprlock.enable = true; # registers the PAM service hyprlock needs
    # Polkit password prompts (udisksctl, systemctl, 1Password's SSH agent…): Soteria, a Rust GTK agent run as a
    # user service in the graphical session. It replaced the bar's own AUTH plate (PolkitPanel.qml).
    security.soteria.enable = true;
    services.upower.enable = true; # battery for the bar

    # Electron and Chromium apps (Obsidian, 1Password, Discord) run natively on Wayland instead of
    # through XWayland: sharp at fractional scales, and pens arrive as pens, with pressure.
    environment.sessionVariables.NIXOS_OZONE_WL = "1";

    home-manager.sharedModules = [
      # nixpkgs' NetBird module renames netbird-ui to netbird-ui-<client> throughout its desktop
      # file, the store path in Icon= included, so the icon points at a path that doesn't exist.
      # This copy, which takes precedence, has the real one.
      (
        { osConfig, lib, ... }:
        let
          netbird = osConfig.services.netbird;
        in
        # The wrapper follows the global ui.enable (on with a graphical session), not the client's.
        lib.mkIf (netbird.clients ? wt0 && netbird.ui.enable) {
          xdg.dataFile."applications/netbird-wt0.desktop".text = lib.generators.toINI { } {
            "Desktop Entry" = {
              Name = "NetBird @ netbird-wt0";
              Comment = "NetBird desktop client";
              Exec = "env WEBKIT_DISABLE_DMABUF_RENDERER=1 netbird-ui-wt0";
              Icon = "${netbird.ui.package}/share/icons/hicolor/256x256/apps/netbird.png";
              Type = "Application";
              Terminal = false;
              Categories = "Utility;";
              Keywords = "netbird;";
              StartupWMClass = "org.wails.netbird";
            };
          };
        }
      )
      (
        {
          config,
          osConfig,
          lib,
          pkgs,
          ...
        }:
        let
          theme = "${config.xdg.stateHome}/theme";
          mono = config.stylix.fonts.monospace.name;
          # Set by the convertible module (2-in-1s).
          convertible = osConfig.hardware.sensor.iio.enable;

          # The command station's readings, in sections the bar parses (Station.qml). It runs every
          # two seconds, so it reads files with bash builtins rather than starting a process per
          # file, and only the sensors the station shows: some (cros_ec, iwlwifi) take tens of
          # milliseconds to answer.
          stationProbe = pkgs.writeShellScript "station-probe" ''
            PATH=${
              lib.makeBinPath [
                pkgs.coreutils
                pkgs.iproute2
              ]
            }
            value() { local v; read -r v < "$1" 2>/dev/null && echo "$v"; }

            echo @stat
            while read -r l; do [[ $l == cpu* ]] && echo "$l"; done < /proc/stat
            echo @mem
            while read -r l; do [[ $l == @(MemTotal|MemAvailable|SwapTotal|SwapFree):* ]] && echo "$l"; done < /proc/meminfo
            echo @load; value /proc/loadavg
            echo @uptime; value /proc/uptime
            echo @freq
            for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq; do value "$f"; done
            echo @temp
            for h in /sys/class/hwmon/hwmon*; do
              name=$(value "$h/name")
              case $name in
                k10temp | coretemp | amdgpu | nvme) ;;
                *) continue ;;
              esac
              for t in "$h"/temp*_input; do
                [ -f "$t" ] || continue
                label=$(value "''${t%_input}_label") || label=temp
                case $label in Tctl | Package* | edge | Composite) echo "$name|$label|$(value "$t")" ;; esac
              done
            done
            echo @gpu
            for d in /sys/class/drm/card[0-9]*/device; do
              [ -f "$d/gpu_busy_percent" ] || continue
              echo "$(value "$d/gpu_busy_percent") $(value "$d/mem_info_vram_used") $(value "$d/mem_info_vram_total")"
              break
            done
            echo @bat
            for b in /sys/class/power_supply/BAT*; do
              [ -d "$b" ] || continue
              for f in capacity status power_now energy_now energy_full current_now charge_now charge_full voltage_now; do
                [ -f "$b/$f" ] && echo "$f $(value "$b/$f")"
              done
              break
            done
            echo @route; ip -4 route show default
            echo @addr; ip -4 -br addr
            echo @net
            { read -r; read -r; while IFS= read -r l; do echo "$l"; done; } < /proc/net/dev
            echo @df; df -B1 --output=target,size,used / /boot 2>/dev/null | { read -r; while read -r l; do echo "$l"; done; }
          '';

          # What the station's header shows and only changes with a reboot or switch.
          stationInfo = pkgs.writeShellScript "station-info" ''
            read -r host < /proc/sys/kernel/hostname; echo "$host"
            ${pkgs.coreutils}/bin/uname -r
            # The file has no trailing newline, so it's read rather than printed.
            read -r version < /run/current-system/nixos-version; echo "$version"
            /run/current-system/sw/bin/nixos-version --configuration-revision 2>/dev/null || echo
          '';
          sans = config.stylix.fonts.sansSerif.name;
          # Every terminal joins the one running kitty (a window in it) instead of starting another.
          terminal = pkgs.writeShellScript "kitty-single" ''
            exec ${config.programs.kitty.package}/bin/kitty --single-instance "$@"
          '';
          cosmosPower = pkgs.rustPlatform.buildRustPackage {
            pname = "cosmos-power";
            version = "0.1.0";
            src = ./cosmos-power;
            cargoLock.lockFile = ./cosmos-power/Cargo.lock;
            meta.mainProgram = "cosmos-power";
          };
          # The Rust shell (./cosmos-shell): the one top bar and the power menu (`cosmos-shell power`); Quickshell keeps the
          # launcher, pages and other menus for now.
          cosmosShell = pkgs.rustPlatform.buildRustPackage {
            pname = "cosmos-shell";
            version = "0.1.0";
            src = ./cosmos-shell;
            cargoLock.lockFile = ./cosmos-shell/Cargo.lock;
            nativeBuildInputs = [
              pkgs.pkg-config
              pkgs.wrapGAppsHook4
            ];
            buildInputs = [
              pkgs.gtk4
              pkgs.gtk4-layer-shell
            ];
            preFixup = ''
              gappsWrapperArgs+=(
                --set COSMOS_CONVERTIBLE ${if convertible then "1" else "0"}
                --set COSMOS_SANS_FONT ${lib.escapeShellArg sans}
                --set COSMOS_LAB_CMD ${
                  lib.escapeShellArg (
                    lib.optionalString (osConfig.monitor.labCommand != null) "${osConfig.monitor.labCommand}"
                  )
                }
                --prefix PATH : ${
                  lib.makeBinPath (
                    [
                      config.services.swaync.package
                      config.programs.quickshell.package
                      config.programs.kitty.package
                      config.services.cliphist.package
                      config.cosmos.wallpaper
                      osConfig.programs.niri.package
                      osConfig.systemd.package
                      pkgs.coreutils
                      pkgs.iproute2 # ip -4 -br addr for Command Station network addresses
                      pkgs.util-linux # lsblk for removable drive details
                      pkgs.udisks # udisksctl for mount, unmount and safe eject
                      pkgs.swayosd
                      pkgs.brightnessctl
                      pkgs.wireplumber
                      pkgs.pulseaudio # pactl subscribe and JSON device/stream snapshots
                      pkgs.pipewire # pw-mon and pw-dump for privacy capture indicators
                      pkgs.networkmanager # nmcli for Wi-Fi scan and connect
                      pkgs.pwvucontrol # full audio mixer fallback
                      pkgs.overskride # full Bluetooth GUI fallback
                      pkgs.networkmanagerapplet # nm-connection-editor fallback
                      pkgs.gammastep
                      pkgs.wf-recorder
                      pkgs.slurp
                      pkgs.grim
                      pkgs.satty
                      pkgs.ffmpeg
                      pkgs.libnotify
                      pkgs.wl-clipboard
                      pkgs.xdg-utils
                      pkgs.curl # remote MPRIS album art fetch
                      pkgs.playerctl # fallback when no active MPRIS player is running
                    ]
                    ++ lib.optionals convertible [
                      pkgs.evtest
                      pkgs.iio-niri
                      pkgs.wvkbd
                    ]
                  )
                }
              )
            '';
            meta.mainProgram = "cosmos-shell";
          };
        in
        {
          home.packages = with pkgs; [
            brightnessctl
            playerctl
            grim
            slurp
            wl-clipboard
            libnotify # notify-send, for scripts to reach swaync
            pwvucontrol
            overskride
            networkmanagerapplet
            cosmosShell
          ];

          # networkmanagerapplet ships nm-connection-editor (used as Quick Settings' GUI fallback) along with an
          # XDG autostart entry for nm-applet; mask the autostart so nm-applet doesn't add a duplicate Wi-Fi tray icon.
          xdg.configFile."autostart/nm-applet.desktop".text = ''
            [Desktop Entry]
            Type=Application
            Name=Network
            Hidden=true
          '';

          # The bar, on the first screen. Restarted when its build changes.
          systemd.user.services.cosmos-shell = {
            Unit = {
              Description = "cosmos-shell, the top bar";
              PartOf = [ config.wayland.systemd.target ];
              After = [ config.wayland.systemd.target ];
              X-Restart-Triggers = [ "${cosmosShell}" ];
            };
            Service = {
              ExecStart = lib.getExe cosmosShell;
              Restart = "on-failure";
              RestartSec = 2;
            };
            Install.WantedBy = [ config.wayland.systemd.target ];
          };

          # Battery notifications (./cosmos-power, Rust): plugged in / on battery with the level and time, and warnings
          # at 15, 10 and 5 %, all in one notification slot with UPower's battery icon. It replaced poweralertd, whose
          # titles were raw device names ("Power status: CROS_USBPD_CHARGER0") with one per charger device. It idles
          # where there's no battery.
          systemd.user.services.cosmos-power = {
            Unit = {
              Description = "Battery notifications from UPower";
              PartOf = [ config.wayland.systemd.target ];
              After = [ config.wayland.systemd.target ];
            };
            Service = {
              ExecStart = lib.getExe cosmosPower;
              Restart = "on-failure";
              RestartSec = 2;
            };
            Install.WantedBy = [ config.wayland.systemd.target ];
          };

          programs.kitty = {
            enable = true;
            settings = {
              window_padding_width = 8;
              confirm_os_window_close = 0;
              enable_audio_bell = false;
              scrollback_lines = 10000;
              cursor_shape = "beam";
              tab_bar_edge = "top";
              tab_bar_style = "powerline";
            };
          };

          # kitty from the launcher (its desktop entry) joins the running instance too, as the niri keys and the bar's
          # terminals do.
          xdg.desktopEntries.kitty = {
            name = "kitty";
            genericName = "Terminal emulator";
            comment = "Fast, feature-rich, GPU based terminal";
            icon = "kitty";
            exec = "kitty --single-instance";
            categories = [
              "System"
              "TerminalEmulator"
            ];
          };

          # The bar: Quickshell, from ./quickshell plus a generated Config.qml with the paths and
          # font it needs. Colours come from the theme's quickshell.json (theme.nix).
          programs.quickshell = {
            enable = true;
            configs.bar = pkgs.runCommand "quickshell-bar" { } ''
              mkdir $out
              cp ${./quickshell}/*.qml $out/
              cat > $out/Config.qml <<'QML'
              pragma Singleton
              import Quickshell

              Singleton {
                  readonly property string themeFile: "${theme}/quickshell.json"
                  readonly property string font: "${mono}"
                  readonly property string sans: "${sans}"
                  readonly property string brightnessctl: "${pkgs.brightnessctl}/bin/brightnessctl"
                  readonly property string stationProbe: "${stationProbe}"
                  readonly property string wallpaper: "${theme}/wallpaper"
                  readonly property string coreutils: "${pkgs.coreutils}/bin"
                  readonly property string terminal: "${terminal}"
                  readonly property string systemdRun: "${pkgs.systemd}/bin/systemd-run"
                  readonly property string notifySend: "${pkgs.libnotify}/bin/notify-send"
                  readonly property string swayncClient: "${config.services.swaync.package}/bin/swaync-client"
                  readonly property string swayosdClient: "${config.services.swayosd.package}/bin/swayosd-client"
                  readonly property string wlCopy: "${pkgs.wl-clipboard}/bin/wl-copy"
                  readonly property string xdgOpen: "${pkgs.xdg-utils}/bin/xdg-open"
                  readonly property string satty: "${pkgs.satty}/bin/satty"
                  readonly property string bash: "${pkgs.bash}/bin/bash"
                  readonly property string slurp: "${pkgs.slurp}/bin/slurp"
                  readonly property string wfRecorder: "${pkgs.wf-recorder}/bin/wf-recorder"
                  readonly property string gammastep: "${pkgs.gammastep}/bin/gammastep"
                  readonly property string ffmpeg: "${pkgs.ffmpeg}/bin/ffmpeg"
                  readonly property string lsblk: "${lib.getExe' pkgs.util-linux "lsblk"}"
                  readonly property string findmnt: "${lib.getExe' pkgs.util-linux "findmnt"}"
                  readonly property string udevadm: "${lib.getExe' pkgs.systemd "udevadm"}"
                  readonly property string udisksctl: "${lib.getExe' pkgs.udisks "udisksctl"}"
                  readonly property string cliphist: "${config.services.cliphist.package}/bin/cliphist"
                  readonly property string stationInfo: "${stationInfo}"
                  // Empty where the bar can't reach the homelab (Homelab.qml).
                  readonly property string homelab: "${
                    lib.optionalString (osConfig.monitor.labCommand != null) "${osConfig.monitor.labCommand}"
                  }"
                  readonly property string wallpaperCommand: "${config.cosmos.wallpaper}/bin/wallpaper"
                  readonly property string wallpaperCurrent: "${theme}/current"
                  readonly property string wallpaperDir: "${config.cosmos.wallpaperDir}"
                  readonly property string wallpaperLibrary: "${config.xdg.dataHome}/wallpapers"
                  // 2-in-1s (the convertible module): tablet mode, rotation and the on-screen
                  // keyboard (Tablet.qml). Empty elsewhere.
                  readonly property bool convertible: ${lib.boolToString convertible}
                  readonly property string evtest: "${lib.optionalString convertible (lib.getExe pkgs.evtest)}"
                  readonly property string iioNiri: "${lib.optionalString convertible (lib.getExe pkgs.iio-niri)}"
                  readonly property string wvkbd: "${lib.optionalString convertible (lib.getExe' pkgs.wvkbd "wvkbd-mobintl")}"
                  readonly property string grim: "${lib.getExe pkgs.grim}"
              }
              QML
            '';
            activeConfig = "bar";
            systemd.enable = true;
          };
          systemd.user.services.quickshell.Unit = {
            # Stop with the session, and restart when the bar's files change.
            PartOf = [ config.wayland.systemd.target ];
            X-Restart-Triggers = [ "${config.programs.quickshell.configs.bar}" ];
          };

          # Notifications: SwayNotificationCenter (popups top right, the centre with history and do-not-disturb on
          # Mod+Shift+N / Mod+N). Its stock stylesheet, then the wallpaper's colours (theme.nix's swaync.css, reloaded
          # live on a wallpaper change), then rounder, flatter shapes on the way to Material 3.
          services.swaync = {
            enable = true;
            settings = {
              positionX = "right";
              positionY = "top";
              control-center-margin-top = 8;
              control-center-margin-right = 8;
              control-center-margin-bottom = 8;
              control-center-width = 420;
              notification-window-width = 400;
              timeout = 7;
              timeout-low = 4;
              timeout-critical = 0;
              widgets = [
                "inhibitors"
                "title"
                "dnd"
                "mpris"
                "notifications"
              ];
              widget-config.title = {
                text = "Notifications";
                clear-all-button = true;
                button-text = "Clear all";
              };
              # niri announces every screenshot itself, with no way to turn it off; the bar's Screenshots.qml posts
              # a fuller one (path, annotate on click).
              notification-visibility.niri-screenshot = {
                app-name = "^niri$";
                summary = "^Screenshot captured$";
                state = "ignored";
              };
            };
            style = ''
              @import url("file://${config.services.swaync.package}/etc/xdg/swaync/style.css");
              @import url("file://${theme}/swaync.css");

              .notification-row .notification-background .notification,
              .control-center .notification-row .notification-background .notification {
                box-shadow: none;
              }
              .control-center {
                box-shadow: none;
              }
              /* Room around the text (the stock style has 4 px), a lighter title, and a softer body. */
              .notification-row .notification-background .notification .notification-default-action {
                padding: 12px 16px;
              }
              .notification-row .notification-background .notification .notification-default-action .notification-content .text-box .summary {
                font-size: 15px;
                font-weight: 600;
              }
              .notification-row .notification-background .notification .notification-default-action .notification-content .text-box .body {
                font-size: 14px;
                opacity: 0.85;
              }
            '';
          };
          # The look above replaces Stylix's.
          stylix.targets.swaync.enable = false;

          # The OSD for volume, mic, brightness and the keyboard light: swayosd, a pill low in the middle of the screen.
          # It only shows changes made through swayosd-client (niri's keys, the bar's scroll steps, KbdLight).
          # Uses the wallpaper's Material 3 Expressive roles (cosmos-shell.css); theme.nix restarts it on wallpaper change.
          services.swayosd = {
            enable = true;
            stylePath = pkgs.writeText "swayosd.css" ''
              @import url("file://${config.services.swayosd.package}/etc/xdg/swayosd/style.css");
              @import url("file://${theme}/cosmos-shell.css");

              window#osd {
                border-radius: 999px;
                border: 1px solid alpha(@outline_variant, 0.45);
                background: alpha(@surface_container_low, 0.94);
              }
              window#osd image,
              window#osd label {
                color: @on_surface;
              }
              window#osd trough,
              window#osd segment {
                border-radius: 999px;
                background: @surface_container_highest;
              }
              window#osd progress,
              window#osd segment.active {
                border-radius: 999px;
                background: @primary;
              }
            '';
          };

          # Clipboard history: every copy, text and images, for the bar's picker (ClipboardPanel.qml).
          services.cliphist = {
            enable = true;
            allowImages = true;
          };

          # The lock screen, Material 3 Expressive: blurred wallpaper, bold Bricolage Grotesque clock and date,
          # and a pill password field using the wallpaper's M3 roles from hyprlock.conf (theme.nix).
          programs.hyprlock = {
            enable = true;
            settings = {
              general = {
                hide_cursor = true;
                ignore_empty_input = true;
              };
              background = [
                {
                  path = "${theme}/wallpaper";
                  color = "$surface";
                  blur_passes = 3;
                  blur_size = 8;
                  brightness = 0.6;
                }
              ];
              label = [
                {
                  text = "$TIME";
                  color = "$on_surface";
                  font_family = "Bricolage Grotesque";
                  font_size = 96;
                  position = "0, 180";
                  halign = "center";
                  valign = "center";
                }
                {
                  text = ''cmd[update:60000] date +"%A, %-d %B"'';
                  color = "$on_surface_variant";
                  font_family = sans;
                  font_size = 20;
                  position = "0, 90";
                  halign = "center";
                  valign = "center";
                }
              ];
              input-field = [
                {
                  size = "320, 56";
                  position = "0, -40";
                  halign = "center";
                  valign = "center";
                  rounding = -1; # fully round ends
                  outline_thickness = 2;
                  outer_color = "$outline_variant";
                  inner_color = "$surface_container_low";
                  font_color = "$on_surface";
                  font_family = sans;
                  placeholder_text = "Password";
                  fail_text = "$FAIL";
                  check_color = "$primary";
                  fail_color = "$error";
                  capslock_color = "$tertiary";
                  dots_size = 0.22;
                  dots_spacing = 0.35;
                  fade_on_empty = false;
                }
              ];
            };
          };

          services.hypridle = {
            enable = true;
            settings = {
              general = {
                # hyprlock, once: `loginctl lock-session` (Mod+Alt+L, the power menu, idle, sleep) all end up here.
                # If hyprlock ever dies, niri keeps the session locked; from a TTY,
                # `WAYLAND_DISPLAY=wayland-1 hyprlock` brings the prompt back.
                lock_cmd = "pidof hyprlock || hyprlock";
                before_sleep_cmd = "loginctl lock-session";
              };
              listener = [
                {
                  timeout = 60;
                  on-timeout = "${lib.getExe cosmosShell} kbdlight idle-on";
                  on-resume = "${lib.getExe cosmosShell} kbdlight idle-off";
                }
                {
                  timeout = 300;
                  on-timeout = "loginctl lock-session";
                }
              ]
              ++ (
                if osConfig.desktop.idleSuspend then
                  [
                    {
                      timeout = 900;
                      on-timeout = "systemctl suspend-then-hibernate";
                    }
                  ]
                else
                  [
                    {
                      timeout = 600;
                      on-timeout = "niri msg action power-off-monitors";
                      on-resume = "niri msg action power-on-monitors";
                    }
                  ]
              );
            };
          };
        }
      )
    ];
  };
}
