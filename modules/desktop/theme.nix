# modules/desktop/theme.nix
# One colour scheme across the desktop, taken from the wallpaper.
#
# Build time: Stylix's palette generator gives every image in ./wallpapers a base16 palette,
# cached in the store next to the image. Stylix also themes GTK, Qt, the console and fonts,
# statically, from the default wallpaper.
#
# Runtime: `wallpaper` sets an image with awww and has matugen render the colour files that
# kitty, the Quickshell bar, hyprlock and niri include. A wallpaper built into the system uses
# its cached palette; any other image (one added since the last rebuild, or a path given to
# `wallpaper`) gets one from matugen's Material You colours, cached by the image's hash.
{ inputs, ... }:
let
  polarity = "dark";
  defaultWallpaper = "Frieren.png";
  # Where the repo is checked out; the wallpaper picker lists this folder.
  repoWallpapers = "/Cosmos/modules/desktop/wallpapers";
in
{
  flake.modules.nixos.wayland = {
    # Both compositors import the wayland module; the key keeps this part from applying twice.
    key = "cosmos/desktop/theme";

    imports = [
      inputs.stylix.nixosModules.stylix

      (
        {
          lib,
          pkgs,
          ...
        }:
        let
          isImage = name: builtins.match ".*\\.(png|jpe?g|webp)" (lib.toLower name) != null;
          wallpapers = builtins.attrNames (
            lib.filterAttrs (name: type: type == "regular" && isImage name) (builtins.readDir ./wallpapers)
          );

          # Shared jq filter: keeps matugen's full Material 3 Expressive `.colors` roles and derives
          # a clean dark `.base16` palette (plus `accent`) from them for terminal/editor targets.
          paletteJq = ''
            .colors as $c
            | def m($k): $c[$k].dark.color as $v
                | { default: { color: $v }, dark: { color: $v }, light: { color: $v } };
            {
              colors: $c,
              base16: {
                base00: m("surface"),
                base01: m("surface_container"),
                base02: m("surface_container_highest"),
                base03: m("outline"),
                base04: m("on_surface_variant"),
                base05: m("on_surface"),
                base06: m("inverse_surface"),
                base07: m("primary_fixed"),
                base08: m("error"),
                base09: m("tertiary_fixed_dim"),
                base0a: m("secondary"),
                base0b: m("tertiary"),
                base0c: m("primary_fixed_dim"),
                base0d: m("primary"),
                base0e: m("secondary_fixed_dim"),
                base0f: m("on_error_container"),
                accent: m("primary")
              }
            }
          '';

          # Built at eval/build time with matugen (Material 3 Expressive) so every repo wallpaper
          # has both real M3 Expressive roles and a matching dark base16 palette cached in the store.
          matugenPalette =
            image:
            pkgs.runCommand "palette-matugen.json"
              {
                inherit image polarity;
                nativeBuildInputs = [
                  pkgs.matugen
                  pkgs.jq
                ];
              }
              ''
                matugen image "$image" --type scheme-expressive --mode "$polarity" --source-color-index 0 --dry-run --json hex \
                  | jq ${lib.escapeShellArg paletteJq} > "$out"
              '';

          # ~/.local/share/wallpapers: each image, and <image>.palette.json beside it.
          library = pkgs.linkFarm "wallpapers" (
            lib.concatMap (
              name:
              let
                image = ./wallpapers + "/${name}";
              in
              [
                {
                  inherit name;
                  path = image;
                }
                {
                  name = "${name}.palette.json";
                  path = matugenPalette image;
                }
              ]
            ) wallpapers
          );
        in
        {
          # Expressive display font (Bricolage Grotesque), Material Symbols Rounded for shell icons,
          # and Symbols Nerd Font as a fallback for Nerd Font glyphs in window titles and prompts.
          fonts.packages = [
            (pkgs.google-fonts.override { fonts = [ "BricolageGrotesque" ]; })
            pkgs.material-symbols
            pkgs.nerd-fonts.symbols-only
          ];

          stylix = {
            enable = true;
            # nixos-unstable and Home Manager are 27.05, Stylix still says 26.11 (master, 2026-12-03), so every
            # rebuild warned. Remove once Stylix's release (stylix/release.nix) catches up.
            enableReleaseChecks = false;
            image = ./wallpapers + "/${defaultWallpaper}";
            inherit polarity;
            fonts = {
              sansSerif = {
                package = pkgs.plus-jakarta-sans;
                name = "Plus Jakarta Sans";
              };
              monospace = {
                package = pkgs.nerd-fonts.caskaydia-cove;
                name = "CaskaydiaCove Nerd Font";
              };
            };
            # A full icon theme, so apps that send icon names (udiskie's drives, tray items) get them;
            # hicolor alone has almost none.
            icons = {
              enable = true;
              package = pkgs.papirus-icon-theme;
              dark = "Papirus-Dark";
              light = "Papirus-Light";
            };
            # kitty's background only, so its text stays solid; niri blurs the wallpaper behind it
            # (niri.kdl).
            opacity.terminal = 0.85;
          };

          home-manager.sharedModules = [
            (
              { config, lib, ... }:
              let
                stateDir = "${config.xdg.stateHome}/theme";
                pkill = "${pkgs.procps}/bin/pkill";
                c = name: "{{base16.${name}.default.hex}}";
                bare = name: "{{base16.${name}.default.hex_stripped}}";
                # One of Stylix's own mustache templates, rewritten for matugen so the two stay in
                # step: #{{base0X-hex}} and rgba({{base0X-dec-r}}, …, a) become matugen's names.
                fromStylix =
                  name: template:
                  pkgs.runCommand "${name}.template" { } ''
                    sed -E \
                      -e 's/#\{\{(base0[0-9A-F])-hex\}\}/{{base16.\L\1\E.default.hex}}/g' \
                      -e 's/rgba\(\{\{(base0[0-9A-F])-dec-r\}\}, \{\{base0[0-9A-F]-dec-g\}\}, \{\{base0[0-9A-F]-dec-b\}\}, ([0-9.]+)\)/alpha({{base16.\L\1\E.default.hex}}, \2)/g' \
                      ${template} > "$out"
                    # Fail if Stylix's template grows a placeholder this doesn't convert.
                    if grep -E -- '-hex\}\}|-dec-' "$out"; then exit 1; fi
                  '';
                # A tinted-theming template (what Stylix themes Helix and Zed from): its scheme name, author
                # and variant become fixed words, then the colours convert as above.
                fromTinted =
                  name: template:
                  pkgs.runCommand "${name}.tinted" { } ''
                    sed -e 's/Base16 {{scheme-name}}/Cosmos/g' -e 's/{{scheme-name}}/Cosmos/g' \
                      -e 's/{{scheme-author}}/Cosmos/g' -e 's/{{scheme-variant}}/${polarity}/g' \
                      ${fromStylix name template} > "$out"
                  '';
                # The base16 colours, plus `accent`, which `wallpaper` picks from them (with_accent).
                bases =
                  map (n: "base0${n}") [
                    "0"
                    "1"
                    "2"
                    "3"
                    "4"
                    "5"
                    "6"
                    "7"
                    "8"
                    "9"
                    "a"
                    "b"
                    "c"
                    "d"
                    "e"
                    "f"
                  ]
                  ++ [ "accent" ];

                m3 = name: "{{colors.${name}.dark.hex}}";
                m3Bare = name: "{{colors.${name}.dark.hex_stripped}}";
                m3Rgb =
                  name: "{{colors.${name}.dark.red}}, {{colors.${name}.dark.green}}, {{colors.${name}.dark.blue}}";
                m3LockRoles = [
                  "surface"
                  "surface_container_low"
                  "surface_container"
                  "on_surface"
                  "on_surface_variant"
                  "outline_variant"
                  "primary"
                  "secondary"
                  "tertiary"
                  "error"
                ];

                templates = {
                  # The Quickshell bar watches this file and recolours itself.
                  "quickshell.json" = {
                    text = builtins.toJSON (lib.genAttrs bases c);
                  };

                  # cosmos-shell's Material 3 Expressive colour roles, directly from matugen's HCT palette.
                  # The bar watches this file and recolours itself live.
                  "cosmos-shell.css" = {
                    text = ''
                      @define-color surface ${m3 "surface"};
                      @define-color surface_dim ${m3 "surface_dim"};
                      @define-color surface_bright ${m3 "surface_bright"};
                      @define-color surface_container_lowest ${m3 "surface_container_lowest"};
                      @define-color surface_container_low ${m3 "surface_container_low"};
                      @define-color surface_container ${m3 "surface_container"};
                      @define-color surface_container_high ${m3 "surface_container_high"};
                      @define-color surface_container_highest ${m3 "surface_container_highest"};
                      @define-color on_surface ${m3 "on_surface"};
                      @define-color on_surface_variant ${m3 "on_surface_variant"};
                      @define-color outline ${m3 "outline"};
                      @define-color outline_variant ${m3 "outline_variant"};
                      @define-color primary ${m3 "primary"};
                      @define-color on_primary ${m3 "on_primary"};
                      @define-color primary_container ${m3 "primary_container"};
                      @define-color on_primary_container ${m3 "on_primary_container"};
                      @define-color secondary ${m3 "secondary"};
                      @define-color on_secondary ${m3 "on_secondary"};
                      @define-color secondary_container ${m3 "secondary_container"};
                      @define-color on_secondary_container ${m3 "on_secondary_container"};
                      @define-color tertiary ${m3 "tertiary"};
                      @define-color on_tertiary ${m3 "on_tertiary"};
                      @define-color tertiary_container ${m3 "tertiary_container"};
                      @define-color on_tertiary_container ${m3 "on_tertiary_container"};
                      @define-color error ${m3 "error"};
                      @define-color on_error ${m3 "on_error"};
                      @define-color error_container ${m3 "error_container"};
                      @define-color on_error_container ${m3 "on_error_container"};
                      @define-color inverse_surface ${m3 "inverse_surface"};
                      @define-color inverse_on_surface ${m3 "inverse_on_surface"};
                      @define-color scrim ${m3 "scrim"};
                    '';
                  };

                  # swaync's stylesheet variables (its style imports this after its stock one), reloaded in place.
                  "swaync.css" = {
                    text = ''
                      :root {
                        --cc-bg: rgba(${m3Rgb "surface_container_low"}, 0.95);
                        --noti-border-color: rgba(${m3Rgb "outline_variant"}, 0.5);
                        --noti-bg: ${m3Rgb "surface_container"};
                        --noti-bg-alpha: 0.96;
                        --noti-bg-darker: ${m3 "surface_container_lowest"};
                        --noti-bg-hover: ${m3 "surface_container_high"};
                        --noti-bg-focus: rgba(${m3Rgb "surface_container_highest"}, 0.8);
                        --noti-close-bg: ${m3 "surface_container_highest"};
                        --noti-close-bg-hover: ${m3 "secondary_container"};
                        --text-color: ${m3 "on_surface"};
                        --text-color-disabled: ${m3 "on_surface_variant"};
                        --bg-selected: ${m3 "primary"};
                        --border-radius: 24px;
                      }
                    '';
                    # Only with swaync up, and never for long: swaync-client waits forever for a swaync that isn't
                    # running, as at boot, when Home Manager renders this before any session (a 5-minute boot stall).
                    hook = "${pkgs.procps}/bin/pgrep -x swaync >/dev/null && ${pkgs.coreutils}/bin/timeout 3 ${pkgs.swaynotificationcenter}/bin/swaync-client --reload-css --skip-wait || true";
                  };

                  "kitty.conf" = {
                    text = ''
                      foreground ${c "base05"}
                      background ${c "base00"}
                      selection_foreground ${c "base00"}
                      selection_background ${c "base05"}
                      cursor ${c "base05"}
                      cursor_text_color ${c "base00"}
                      url_color ${c "base04"}
                      active_border_color ${c "base03"}
                      inactive_border_color ${c "base01"}
                      tab_bar_background ${c "base01"}
                      active_tab_foreground ${c "base05"}
                      active_tab_background ${c "base02"}
                      inactive_tab_foreground ${c "base04"}
                      inactive_tab_background ${c "base01"}
                      color0 ${c "base00"}
                      color1 ${c "base08"}
                      color2 ${c "base0b"}
                      color3 ${c "base0a"}
                      color4 ${c "base0d"}
                      color5 ${c "base0e"}
                      color6 ${c "base0c"}
                      color7 ${c "base05"}
                      color8 ${c "base03"}
                      color9 ${c "base08"}
                      color10 ${c "base0b"}
                      color11 ${c "base0a"}
                      color12 ${c "base0d"}
                      color13 ${c "base0e"}
                      color14 ${c "base0c"}
                      color15 ${c "base07"}
                      color16 ${c "base09"}
                      color17 ${c "base0f"}
                      color18 ${c "base01"}
                      color19 ${c "base02"}
                      color20 ${c "base04"}
                      color21 ${c "base06"}
                    '';
                    # kitty rereads its config on SIGUSR1. nixpkgs wraps kitty, so the process is
                    # named .kitty-wrapped.
                    hook = "${pkill} -USR1 '^\\.?kitty' || true";
                  };

                  # A CSS snippet for every Obsidian vault on this machine. Obsidian watches its
                  # snippets folder and restyles open windows at once; the hook copies it in (a
                  # symlink's target changing goes unnoticed) and switches it on the first time.
                  "obsidian.css" = {
                    text = ''
                      /* Written by `wallpaper` (theme.nix); edits are overwritten. */
                      .theme-dark {
                        --color-base-00: ${c "base00"};
                        --color-base-05: ${c "base00"};
                        --color-base-10: ${c "base01"};
                        --color-base-20: ${c "base01"};
                        --color-base-25: ${c "base02"};
                        --color-base-30: ${c "base02"};
                        --color-base-35: ${c "base03"};
                        --color-base-40: ${c "base03"};
                        --color-base-50: ${c "base04"};
                        --color-base-60: ${c "base04"};
                        --color-base-70: ${c "base05"};
                        --color-base-100: ${c "base07"};
                        --color-red: ${c "base08"};
                        --color-orange: ${c "base09"};
                        --color-yellow: ${c "base0a"};
                        --color-green: ${c "base0b"};
                        --color-cyan: ${c "base0c"};
                        --color-blue: ${c "base0d"};
                        --color-purple: ${c "base0e"};
                        --color-pink: ${c "base0f"};
                        --color-accent: ${c "accent"};
                        --color-accent-1: ${c "accent"};
                        --color-accent-2: ${c "accent"};
                        --interactive-accent: ${c "accent"};
                        --interactive-accent-hover: ${c "accent"};
                        --text-accent: ${c "accent"};
                        --text-accent-hover: ${c "base07"};
                        --text-on-accent: ${c "base00"};
                        --text-selection: color-mix(in srgb, ${c "accent"} 35%, transparent);
                        --font-interface-theme: "${config.stylix.fonts.sansSerif.name}";
                        --font-text-theme: "${config.stylix.fonts.sansSerif.name}";
                        --font-monospace-theme: "${config.stylix.fonts.monospace.name}";
                      }
                    '';
                    hook = "${obsidianSnippet} ${stateDir}/obsidian.css";
                  };

                  # A KDE colour scheme for Krita (Settings > Themes > Cosmos), read when Krita
                  # starts or the theme is picked again.
                  "krita.colors" = {
                    text =
                      let
                        rgb = n: "{{base16.${n}.default.red}},{{base16.${n}.default.green}},{{base16.${n}.default.blue}}";
                        group = bg: alt: fg: ''
                          BackgroundNormal=${rgb bg}
                          BackgroundAlternate=${rgb alt}
                          ForegroundNormal=${rgb fg}
                          ForegroundInactive=${rgb "base04"}
                          ForegroundActive=${rgb "accent"}
                          ForegroundLink=${rgb "base0d"}
                          ForegroundVisited=${rgb "base0e"}
                          ForegroundNegative=${rgb "base08"}
                          ForegroundNeutral=${rgb "base0a"}
                          ForegroundPositive=${rgb "base0b"}
                          DecorationFocus=${rgb "accent"}
                          DecorationHover=${rgb "accent"}
                        '';
                      in
                      ''
                        [General]
                        ColorScheme=Cosmos
                        Name=Cosmos

                        [Colors:Window]
                        ${group "base01" "base00" "base05"}
                        [Colors:View]
                        ${group "base00" "base01" "base05"}
                        [Colors:Button]
                        ${group "base02" "base01" "base05"}
                        [Colors:Selection]
                        ${group "accent" "accent" "base00"}
                        [Colors:Tooltip]
                        ${group "base01" "base00" "base05"}
                        [Colors:Header]
                        ${group "base01" "base00" "base05"}
                        [Colors:Complementary]
                        ${group "base00" "base01" "base05"}
                        [WM]
                        activeBackground=${rgb "base01"}
                        activeForeground=${rgb "base05"}
                        inactiveBackground=${rgb "base00"}
                        inactiveForeground=${rgb "base04"}
                      '';
                  };

                  # hyprlock reads this each time it starts (both base16 and Material 3 roles).
                  "hyprlock.conf" = {
                    text =
                      lib.concatMapStrings (b: "\$${b} = rgb(${bare b})\n") bases
                      + lib.concatMapStrings (r: "\$${r} = rgb(${m3Bare r})\n") m3LockRoles;
                  };

                  # niri watches included files and reloads them itself.
                  "niri.kdl" = {
                    text = ''
                      layout {
                          focus-ring {
                              active-color "${c "accent"}"
                              inactive-color "${c "base03"}"
                              urgent-color "${c "base08"}"
                          }
                          border {
                              active-color "${c "accent"}"
                              inactive-color "${c "base03"}"
                              urgent-color "${c "base08"}"
                          }
                          tab-indicator {
                              active-color "${c "accent"}"
                              inactive-color "${c "base03"}"
                              urgent-color "${c "base08"}"
                          }
                          insert-hint {
                              color "${c "accent"}60"
                          }
                      }
                      overview {
                          backdrop-color "${c "base00"}"
                      }
                    '';
                  };

                  # GTK reads this when an app starts: apps opened after a change get the new
                  # colours, open ones keep theirs (GTK under niri has no way to reload it live).
                  "gtk.css".file = fromStylix "gtk.css" "${inputs.stylix}/modules/gtk/gtk.css.mustache";
                  # Except swayosd, which is always running: a restart takes the new colours (it holds no state).
                  "gtk.css".hook = "${pkgs.systemd}/bin/systemctl --user try-restart swayosd.service || true";

                  # Qt's style: the Kvantum theme "Cosmos", Stylix's Base16Kvantum in the
                  # wallpaper's colours. Like GTK, Qt apps take it when they start.
                  "kvantum.kvconfig".file = fromStylix "kvconfig" "${inputs.stylix}/modules/qt/kvconfig.mustache";
                  "kvantum.svg".file = fromStylix "kvantum.svg" "${inputs.stylix}/modules/qt/kvantum.svg.mustache";

                  # Helix rereads its config, and so its theme, on SIGUSR1. Stylix's template without the
                  # background, as Stylix does for a see-through terminal, so kitty's opacity shows through.
                  "helix.toml" = {
                    file = fromTinted "helix.toml" (
                      pkgs.runCommand "helix-transparent.mustache" { } ''
                        sed 's/,\? bg = "base00"//g' ${inputs.stylix.inputs.base16-helix}/templates/base16.mustache > "$out"
                      ''
                    );
                    hook = "${pkill} -USR1 '^\\.?hx$' || true";
                  };

                  # Zed watches its themes folder; the theme is copied in rather than linked, so a change
                  # is a write there that Zed sees.
                  "zed.json" = {
                    file = fromTinted "zed.json" "${inputs.stylix.inputs.tinted-zed}/templates/base16.mustache";
                    hook = "${pkgs.coreutils}/bin/install -Dm644 ${stateDir}/zed.json ${config.xdg.configHome}/zed/themes/cosmos.json";
                  };
                };

                # Copies the Obsidian snippet into every vault Obsidian knows and turns it on in
                # vaults that haven't got it yet (Obsidian rereads appearance.json when it changes).
                obsidianSnippet = pkgs.writeShellScript "obsidian-snippet" ''
                  css=$1
                  vaults=${config.xdg.configHome}/obsidian/obsidian.json
                  [ -r "$vaults" ] || exit 0
                  ${pkgs.jq}/bin/jq -r '.vaults[].path' "$vaults" | while IFS= read -r vault; do
                    [ -d "$vault/.obsidian" ] || continue
                    mkdir -p "$vault/.obsidian/snippets"
                    cp "$css" "$vault/.obsidian/snippets/cosmos.css"
                    appearance=$vault/.obsidian/appearance.json
                    [ -s "$appearance" ] || echo '{}' > "$appearance"
                    if ! ${pkgs.jq}/bin/jq -e '(.enabledCssSnippets // []) | index("cosmos")' "$appearance" > /dev/null; then
                      ${pkgs.jq}/bin/jq '.enabledCssSnippets = ((.enabledCssSnippets // []) + ["cosmos"])' "$appearance" > "$appearance.new" \
                        && mv "$appearance.new" "$appearance"
                    fi
                  done
                '';

                matugenConfig = (pkgs.formats.toml { }).generate "matugen.toml" {
                  config = { };
                  templates = lib.mapAttrs' (
                    name: t:
                    lib.nameValuePair (lib.replaceStrings [ "." ] [ "-" ] name) (
                      {
                        input_path = t.file or (pkgs.writeText "${name}.template" t.text);
                        output_path = "${stateDir}/${name}";
                      }
                      // lib.optionalAttrs (t ? hook) { post_hook = t.hook; }
                    )
                  ) templates;
                };

                wallpaper = pkgs.writeShellApplication {
                  name = "wallpaper";
                  runtimeInputs = with pkgs; [
                    awww
                    coreutils
                    diffutils
                    findutils
                    jq
                    matugen
                  ];
                  text = ''
                    library="''${XDG_DATA_HOME:-$HOME/.local/share}/wallpapers"
                    default=$library/${defaultWallpaper}
                    state="''${XDG_STATE_HOME:-$HOME/.local/state}/theme"
                    cache="''${XDG_CACHE_HOME:-$HOME/.cache}/wallpaper-palettes"
                    # Wallpapers set from the checkout (the bar's picker lists it) are matched to
                    # the library by name for their cached palettes.
                    mkdir -p "$state" "$cache"

                    usage() {
                      echo "usage: wallpaper [IMAGE | --restore | --render]"
                      echo "  (none)     open the bar's wallpaper picker"
                      echo "  IMAGE      set IMAGE and theme the desktop from it"
                      echo "  --restore  set the current wallpaper again (run at login)"
                      echo "  --render   rewrite the colour files for the current wallpaper"
                    }

                    # Material 3 Expressive colours from matugen, plus a clean dark base16 derived from them.
                    # shellcheck disable=SC2016 # the $ are jq's
                    palette_jq=${lib.escapeShellArg paletteJq}

                    # Prints the render data for an image: the repo's cached M3 Expressive palette when the
                    # image is a repo wallpaper, otherwise generated with matugen and cached by hash.
                    palette_for() {
                      local img=$1 name sum out
                      name=$(basename "$img")
                      if [[ -f $library/$name.palette.json ]] && cmp -s "$img" "$library/$name"; then
                        echo "$library/$name.palette.json"
                        return
                      fi
                      sum=$(sha256sum "$img" | cut -c1-32)
                      out=$cache/expressive-$sum.json
                      if [[ ! -f $out ]]; then
                        matugen image "$img" --type scheme-expressive --mode ${polarity} --source-color-index 0 --dry-run --json hex \
                          | jq "$palette_jq" > "$out.tmp"
                        mv "$out.tmp" "$out"
                      fi
                      echo "$out"
                    }

                    render() {
                      # Cached palettes live in the Nix store (0444); install unlinks any read-only copy and writes 0644.
                      install -m 0644 "$(palette_for "$1")" "$state/palette.json"
                      matugen --config ${matugenConfig} json "$state/palette.json" > /dev/null
                    }

                    show() {
                      # At login the daemon may still be starting; wait up to 5 seconds for it.
                      local deadline=$((SECONDS + 5))
                      until awww query > /dev/null 2>&1; do
                        (( SECONDS >= deadline )) && { echo "wallpaper: awww-daemon isn't running" >&2; return 0; }
                        sleep 0.2
                      done
                      awww img --transition-type grow "$1"
                    }

                    current() {
                      local img
                      img=$(cat "$state/current" 2> /dev/null || true)
                      [[ -f $img ]] || img=$default
                      echo "$img"
                    }

                    apply() {
                      local img
                      img=$(realpath -s "$1")
                      render "$img"
                      echo "$img" > "$state/current"
                      ln -sfn "$img" "$state/wallpaper"
                      show "$img"
                    }

                    # The picker is the Quickshell bar's (WallpaperPanel.qml); it runs `wallpaper IMAGE`.
                    pick() {
                      ${config.programs.quickshell.package}/bin/qs -c bar ipc call wallpaper toggle
                    }

                    case "''${1:-}" in
                      "") pick ;;
                      --restore) apply "$(current)" ;;
                      --render)
                        img=$(current)
                        render "$img"
                        ln -sfn "$img" "$state/wallpaper"
                        ;;
                      -h | --help) usage ;;
                      *) [[ -f $1 ]] || { usage >&2; exit 1; }; apply "$1" ;;
                    esac
                  '';
                };
              in
              {
                options.cosmos = {
                  wallpaper = lib.mkOption {
                    type = lib.types.package;
                    readOnly = true;
                    description = "The `wallpaper` command, which the bar's picker runs.";
                  };
                  wallpaperDir = lib.mkOption {
                    type = lib.types.str;
                    readOnly = true;
                    description = "The folder the wallpaper picker lists.";
                  };
                };

                config = {
                  cosmos.wallpaper = wallpaper;
                  cosmos.wallpaperDir = repoWallpapers;
                  home.packages = [ wallpaper ];
                  services.awww.enable = true;
                  xdg.dataFile.wallpapers.source = library;

                  # Rewrite the colour files on every switch, so template changes land straight away and
                  # the first login already has them.
                  home.activation.wallpaperTheme = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
                    run ${wallpaper}/bin/wallpaper --render
                  '';

                  # matugen supplies these apps' colours at runtime; Stylix keeps their fonts.
                  stylix.targets = {
                    kitty.colors.enable = false;
                    hyprlock.enable = false;
                    # Needs declared Firefox profiles, and Firefox here keeps its own.
                    firefox.enable = false;
                    # rofi isn't used, and this target still sets home-manager's renamed
                    # programs.rofi.font, which warns on every build.
                    rofi.enable = false;
                    # Both take the wallpaper's palette instead (helix.toml, zed.json above); Zed keeps the
                    # fonts.
                    helix.enable = false;
                    zed.colors.enable = false;
                  };

                  programs.kitty.extraConfig = "include ${stateDir}/kitty.conf";
                  programs.hyprlock.settings.source = "${stateDir}/hyprlock.conf";

                  # Stylix still picks adw-gtk3 and the fonts; the colours come from the wallpaper.
                  xdg.configFile =
                    lib.genAttrs [ "gtk-3.0/gtk.css" "gtk-4.0/gtk.css" ] (_: {
                      source = lib.mkForce (config.lib.file.mkOutOfStoreSymlink "${stateDir}/gtk.css");
                    })
                    // {
                      "Kvantum/Cosmos/Cosmos.kvconfig".source =
                        config.lib.file.mkOutOfStoreSymlink "${stateDir}/kvantum.kvconfig";
                      "Kvantum/Cosmos/Cosmos.svg".source = config.lib.file.mkOutOfStoreSymlink "${stateDir}/kvantum.svg";
                      "helix/themes/cosmos.toml".source = config.lib.file.mkOutOfStoreSymlink "${stateDir}/helix.toml";
                    };
                  xdg.dataFile."krita/color-schemes/Cosmos.colors".source =
                    config.lib.file.mkOutOfStoreSymlink "${stateDir}/krita.colors";
                  # Stylix installs and picks Base16Kvantum, frozen at the default wallpaper's colours.
                  qt.kvantum.settings.General.theme = lib.mkForce "Cosmos";
                };
              }
            )
          ];
        }
      )
    ];
  };
}
