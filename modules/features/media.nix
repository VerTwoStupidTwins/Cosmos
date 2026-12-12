# modules/features/media.nix
# Movies, TV, anime and books on nisaba: SABnzbd downloads from Usenet; Sonarr (TV), Radarr (movies), a second Sonarr
# and Radarr for anime, Bookshelf (books) and two Bazarrs (subtitles, one per pair: it takes one Sonarr and one Radarr) find,
# fetch and file them; Prowlarr keeps the indexers for all
# of them; Recyclarr keeps Sonarr's and Radarr's quality profiles in line with the TRaSH Guides; Jellyfin plays it all,
# transcoding on the Arc Pro B50, and Seerr takes requests.
#
# Everything lives in one subvolume, /tank/media, with downloads/ and library/ side by side: imports are renames (or
# hardlinks) within it, which can't cross bcachefs subvolumes. Downloads unpack on the NVMe (/var/lib/sabnzbd) and land
# on /tank once, finished. Every app's database and Jellyfin's thumbnails stay on the NVMe, so /tank's drives sleep
# until something is downloaded or watched.
#
# lugh fronts the web pages as <app>.gatica.one (media-sites below): Jellyfin and Seerr with their own sign-in, the rest
# behind Pocket ID, since they're set to trust the proxy (auth.method External). Jellyfin also answers the home LAN on
# 8096, for TVs and devices without NetBird.
#
# Wired by media-setup below: NZBgeek in Prowlarr, Prowlarr's link to each app, SABnzbd as each app's download client,
# each app's root folder. By hand in the web pages once (their databases keep it): Jellyfin's libraries, Seerr's link
# to Jellyfin, Sonarr and Radarr. Bazarr's links are set here (bazarrEnv); its languages and providers in its page.
{ config, ... }:
let
  nisaba = config.cosmos.netbird.peers.nisaba.ip;

  media = "/tank/media";
  ports = {
    sonarr = 8989;
    sonarr-anime = 8990;
    radarr = 7878;
    radarr-anime = 7879;
    prowlarr = 9696;
    bazarr = 6767;
    bazarr-anime = 6768;
    sabnzbd = 8080;
    bookshelf = 8787;
    jellyfin = 8096;
    seerr = 5055;
    shoko = 8111;
    kavita = 5000;
    whisparr = 6969;
  };
in
{
  flake.modules.nixos.media =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      secret = name: {
        sopsFile = ../../secrets/nisaba.yaml;
        key = name;
      };
      placeholder = config.sops.placeholder;

      # Every directory under /tank/media, parents first, group media and setgid so new files stay in the group.
      dirs = [
        "downloads"
        "downloads/usenet"
        "downloads/usenet/complete"
        # SABnzbd's categories, made up front: it only makes one at its first download, and until then the apps
        # warn they can't see it.
        "downloads/usenet/complete/tv"
        "downloads/usenet/complete/movies"
        "downloads/usenet/complete/anime"
        "downloads/usenet/complete/anime-movies"
        "downloads/usenet/complete/books"
        "downloads/usenet/complete/adult"
        "library"
        "library/movies"
        "library/tv"
        "library/anime-tv"
        "library/anime-movies"
        "library/books"
        "library/adult"
      ];

      # The services that write to /tank/media: in group media, files group-writable, and never before the subvolume is
      # there (with /tank missing they'd write into the empty mount point on the root filesystem).
      writers = [
        "sonarr"
        "sonarr-anime"
        "radarr"
        "radarr-anime"
        "podman-whisparr"
        "media-av1"
        "bazarr"
        "bazarr-anime"
        "sabnzbd"
        "podman-bookshelf"
      ];
      # A second Sonarr and Radarr for anime, so it gets TRaSH's anime quality definition (one per instance) and its own
      # profiles. The NixOS modules run one of each, so these copy their service: same package and user, own state and
      # port, settings as SECTION__KEY environment variables like the modules'.
      anime =
        app: Name:
        let
          prefix = lib.toUpper app;
          cfg = config.services.${app};
        in
        {
          description = "${Name} for anime";
          after = [ "network.target" ];
          wantedBy = [ "multi-user.target" ];
          environment = {
            "${prefix}__SERVER__PORT" = toString ports."${app}-anime";
            "${prefix}__AUTH__METHOD" = "External";
            "${prefix}__UPDATE__MECHANISM" = "external";
            "${prefix}__UPDATE__AUTOMATICALLY" = "false";
            "${prefix}__LOG__ANALYTICSENABLED" = "false";
            DOTNET_EnableDiagnostics = "0";
          };
          serviceConfig = {
            Type = "simple";
            User = cfg.user;
            Group = cfg.group;
            StateDirectory = "${app}-anime";
            EnvironmentFile = config.sops.templates."${app}-anime.env".path;
            ExecStart = "${lib.getExe cfg.package} -nobrowser -data=/var/lib/${app}-anime";
            Restart = "on-failure";
            CapabilityBoundingSet = "";
            NoNewPrivileges = true;
            ProtectHome = true;
            ProtectClock = true;
            ProtectKernelLogs = true;
            PrivateTmp = true;
            PrivateDevices = true;
            PrivateUsers = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectControlGroups = true;
            RestrictSUIDSGID = true;
            RemoveIPC = true;
            ProtectHostname = true;
            ProtectProc = "invisible";
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            RestrictNamespaces = true;
            RestrictRealtime = true;
            LockPersonality = true;
            SystemCallArchitectures = "native";
            SystemCallFilter = [
              "@system-service"
              "~@privileged"
              "~@debug"
              "~@mount"
              "@chown"
            ];
          };
        };

      # A second Bazarr for the anime pair (it takes one Sonarr and one Radarr), copying the module's service: same
      # package and user, own state and port. Both read their connections from DYNACONF_ variables (bazarrEnv).
      bazarrAnime = {
        description = "Bazarr for anime";
        after = [ "network.target" ];
        wantedBy = [ "multi-user.target" ];
        environment = {
          DYNACONF_analytics__enabled = "@json false";
          DYNACONF_general__auto_update = "@json false";
          DYNACONF_general__port = "@json ${toString ports.bazarr-anime}";
          DYNACONF_sonarr__port = "@json ${toString ports.sonarr-anime}";
          DYNACONF_radarr__port = "@json ${toString ports.radarr-anime}";
          # Its Whisper provider is nabu's subtitle service (subtitles.nix): transcribed and translated by nabu's
          # models, as a fallback when no subtitle site has the episode. Bazarr falls back only in a series search
          # (its Search button, or the API), never in its scheduled search for wanted subtitles. The provider
          # itself is ticked in Bazarr's page, with the others.
          DYNACONF_whisperai__endpoint = "http://nabu.netbird.cloud:9000";
          # The episode's path, from which the service knows the series (for its character names).
          DYNACONF_whisperai__pass_video_name = "@json true";
          DYNACONF_whisperai__timeout = "@json 3600";
          DYNACONF_general__use_whisper_fallback = "@json true";
          DYNACONF_general__use_whisper_fallback_series = "@json true";
        };
        serviceConfig = {
          Type = "exec";
          User = config.services.bazarr.user;
          Group = config.services.bazarr.group;
          StateDirectory = "bazarr-anime";
          StateDirectoryMode = "0700";
          EnvironmentFile = config.sops.templates."bazarr-anime.env".path;
          ExecStart = "${lib.getExe config.services.bazarr.package} --config /var/lib/bazarr-anime --no-update";
          Restart = "on-failure";
          KillSignal = "SIGINT";
          SuccessExitStatus = "0 156";
          CapabilityBoundingSet = "";
          LockPersonality = true;
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateIPC = true;
          PrivateTmp = "disconnected";
          PrivateUsers = true;
          ProcSubset = "pid";
          ProtectClock = true;
          ProtectControlGroups = "strict";
          ProtectHome = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectProc = "invisible";
          ProtectSystem = "full";
          RemoveIPC = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          SystemCallErrorNumber = "EPERM";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
            "~@resources"
          ];
        };
      };
      # Each Bazarr's link to its Sonarr and Radarr; their addresses are Bazarr's defaults (or set above).
      bazarrEnv = sonarr: radarr: ''
        DYNACONF_general__use_sonarr=@json true
        DYNACONF_general__use_radarr=@json true
        DYNACONF_sonarr__apikey=@json "${placeholder."${sonarr}-api-key"}"
        DYNACONF_radarr__apikey=@json "${placeholder."${radarr}-api-key"}"
      '';

      bookshelfUid = 2701;
      whisparrUid = 2702;
      mediaGid = 2700;
      # Wires the apps together through their APIs at every start, adding only what's missing (by name or path), so
      # changes made in the web pages stay: NZBgeek in Prowlarr, Prowlarr's link to each app, SABnzbd as each app's
      # download client with its category, and each app's root folder. The category alone is also corrected on a
      # client that exists: two apps sharing one each see the other's downloads as their own, and block them.
      mediaSetup = {
        description = "Wire the media apps together";
        wantedBy = [ "multi-user.target" ];
        after = [
          "sabnzbd.service"
          "sonarr.service"
          "sonarr-anime.service"
          "radarr.service"
          "radarr-anime.service"
          "podman-whisparr.service"
          "prowlarr.service"
          "podman-bookshelf.service"
        ];
        path = [
          pkgs.curl
          pkgs.jq
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          DynamicUser = true;
          LoadCredential = map (k: "${k}:${config.sops.secrets.${k}.path}") [
            "sonarr-api-key"
            "sonarr-anime-api-key"
            "radarr-api-key"
            "radarr-anime-api-key"
            "whisparr-api-key"
            "prowlarr-api-key"
            "bookshelf-api-key"
            "sabnzbd-api-key"
            "nzbgeek-api-key"
          ];
          # An app still starting (Bookshelf pulls its image on a first boot): try again.
          Restart = "on-failure";
          RestartSec = 60;
        };
        startLimitBurst = 5;
        startLimitIntervalSec = 900;
        script = ''
          key() { cat "$CREDENTIALS_DIRECTORY/$1-api-key"; }
          # api <port> <app key name> <method> <path> [curl args]
          api() {
            local port=$1 k=$2 method=$3 path=$4
            shift 4
            curl -fsS --retry 10 --retry-all-errors --retry-delay 6 -X "$method" \
              -H "X-Api-Key: $(key "$k")" -H "Content-Type: application/json" \
              "http://127.0.0.1:$port$path" "$@"
          }
          setf='def setf($n; $v): .fields |= map(if .name == $n then .value = $v else . end);'

          # SABnzbd as the download client, and the root folder, for one app.
          # app <port> <key name> <api version> <category> <root folder>
          app() {
            local port=$1 k=$2 v=$3 category=$4 root=$5
            if ! api "$port" "$k" GET "/api/$v/downloadclient" | jq -e 'any(.[]; .name == "SABnzbd")' >/dev/null; then
              api "$port" "$k" GET "/api/$v/downloadclient/schema" \
                | jq --arg key "$(key sabnzbd)" --arg cat "$category" "$setf"'
                    first(.[] | select(.implementation == "Sabnzbd"))
                    | .name = "SABnzbd" | .enable = true | .priority = 1
                    | setf("host"; "127.0.0.1") | setf("port"; ${toString ports.sabnzbd}) | setf("apiKey"; $key)
                    | .fields |= map(if (.name | test("^(tv|movie|music|book)Category$")) then .value = $cat else . end)' \
                | api "$port" "$k" POST "/api/$v/downloadclient" --data-binary @- >/dev/null
              echo "$k: SABnzbd added"
            else
              current=$(api "$port" "$k" GET "/api/$v/downloadclient" \
                | jq 'first(.[] | select(.name == "SABnzbd"))')
              if echo "$current" | jq -e --arg cat "$category" \
                'any(.fields[]; (.name | test("^(tv|movie|music|book)Category$")) and .value != $cat)' >/dev/null; then
                echo "$current" \
                  | jq --arg cat "$category" \
                    '.fields |= map(if (.name | test("^(tv|movie|music|book)Category$")) then .value = $cat else . end)' \
                  | api "$port" "$k" PUT "/api/$v/downloadclient/$(echo "$current" | jq .id)" --data-binary @- >/dev/null
                echo "$k: SABnzbd category set to $category"
              fi
            fi
            if ! api "$port" "$k" GET "/api/$v/rootfolder" | jq -e --arg p "$root" 'any(.[]; .path == $p)' >/dev/null; then
              if [ "$v" = v1 ]; then
                # Readarr's root folders carry their defaults: the first quality and metadata profiles.
                jq -n --arg p "$root" \
                  --argjson q "$(api "$port" "$k" GET /api/v1/qualityprofile | jq '.[0].id')" \
                  --argjson m "$(api "$port" "$k" GET /api/v1/metadataprofile | jq '.[0].id')" \
                  '{name: "Books", path: $p, defaultQualityProfileId: $q, defaultMetadataProfileId: $m,
                    defaultMonitorOption: "all", defaultNewItemMonitorOption: "all", defaultTags: [],
                    isCalibreLibrary: false}'
              else
                jq -n --arg p "$root" '{path: $p}'
              fi | api "$port" "$k" POST "/api/$v/rootfolder" --data-binary @- >/dev/null
              echo "$k: root folder $root added"
            fi
          }
          app ${toString ports.sonarr} sonarr v3 tv ${media}/library/tv
          app ${toString ports.sonarr-anime} sonarr-anime v3 anime ${media}/library/anime-tv
          app ${toString ports.radarr} radarr v3 movies ${media}/library/movies
          # Its own category: sharing Sonarr Anime's, each blocked the other's downloads.
          app ${toString ports.radarr-anime} radarr-anime v3 anime-movies ${media}/library/anime-movies
          app ${toString ports.whisparr} whisparr v3 adult ${media}/library/adult
          app ${toString ports.bookshelf} bookshelf v1 books ${media}/library/books

          # Prowlarr: NZBgeek, from its preset.
          prowlarr() { api ${toString ports.prowlarr} prowlarr "$@"; }
          if ! prowlarr GET /api/v1/indexer | jq -e 'any(.[]; .name == "NZBgeek")' >/dev/null; then
            profile=$(prowlarr GET /api/v1/appprofile | jq '.[0].id')
            prowlarr GET /api/v1/indexer/schema \
              | jq --arg key "$(key nzbgeek)" --argjson profile "$profile" "$setf"'
                  first(.[] | select(.name == "NZBgeek"))
                  | .enable = true | .appProfileId = $profile | setf("apiKey"; $key)' \
              | prowlarr POST /api/v1/indexer --data-binary @- >/dev/null
            echo "prowlarr: NZBgeek added"
          fi

          # Prowlarr's apps, which it then keeps in step with its indexers.
          # link <name> <implementation> <port> <key name>
          link() {
            local name=$1 impl=$2 port=$3 k=$4
            if ! prowlarr GET /api/v1/applications | jq -e --arg n "$name" 'any(.[]; .name == $n)' >/dev/null; then
              prowlarr GET /api/v1/applications/schema \
                | jq --arg n "$name" --arg impl "$impl" --arg url "http://127.0.0.1:$port" --arg key "$(key "$k")" "$setf"'
                    first(.[] | select(.implementation == $impl))
                    | .name = $n | .syncLevel = "fullSync"
                    | setf("prowlarrUrl"; "http://127.0.0.1:${toString ports.prowlarr}")
                    | setf("baseUrl"; $url) | setf("apiKey"; $key)' \
                | prowlarr POST /api/v1/applications --data-binary @- >/dev/null
              echo "prowlarr: $name linked"
            fi
          }
          link Sonarr Sonarr ${toString ports.sonarr} sonarr
          link "Sonarr Anime" Sonarr ${toString ports.sonarr-anime} sonarr-anime
          link Radarr Radarr ${toString ports.radarr} radarr
          link "Radarr Anime" Radarr ${toString ports.radarr-anime} radarr-anime
          link Bookshelf Readarr ${toString ports.bookshelf} bookshelf
          link Whisparr Whisparr ${toString ports.whisparr} whisparr
        '';
      };

    in
    {
      users.groups.media.gid = mediaGid;
      users.users.bookshelf = {
        isSystemUser = true;
        uid = bookshelfUid;
        group = "media";
      };
      users.users.whisparr = {
        isSystemUser = true;
        uid = whisparrUid;
        group = "media";
      };
      users.users.kavita.extraGroups = [ "media" ];
      users.users.jellyfin.extraGroups = [
        "media"
        "render"
        "video"
      ];

      systemd.services = lib.mkMerge [
        {
          sonarr-anime = anime "sonarr" "Sonarr";
          # Reads the anime folders in group media; systemd keeps the rest of the system, /tank included, read-only to it.
          shoko.serviceConfig.SupplementaryGroups = [ "media" ];
          radarr-anime = anime "radarr" "Radarr";
          media-setup = mediaSetup;
          # What Jellyfin's own metrics leave out, for node_exporter's textfile collector every 15 s: streams by how
          # they play (from its sessions API), library counts, and the B50's engines (idle time and clock from sysfs; the
          # media GT is the video engines Jellyfin transcodes on).
          media-metrics = {
            description = "Jellyfin streams and the B50's load, for Prometheus";
            after = [ "jellyfin.service" ];
            path = [
              pkgs.curl
              pkgs.jq
            ];
            serviceConfig = {
              Type = "oneshot";
              # Not a throwaway user: its directory would land under /var/lib/private, out of node_exporter's reach.
              User = config.services.jellyfin.user;
              StateDirectory = "media-metrics";
              StateDirectoryMode = "0755";
              LoadCredential = "jellyfin-api-key:${config.sops.secrets.jellyfin-api-key.path}";
            };
            script = ''
              out=$STATE_DIRECTORY/media.prom
              tmp=$(mktemp -p "$STATE_DIRECTORY")
              jf() {
                curl -fsS --max-time 10 \
                  -H "Authorization: MediaBrowser Token=\"$(cat "$CREDENTIALS_DIRECTORY/jellyfin-api-key")\"" \
                  "http://127.0.0.1:${toString ports.jellyfin}$1"
              }
              {
                if sessions=$(jf "/Sessions?activeWithinSeconds=120"); then
                  echo "jellyfin_up 1"
                  jq -r '
                    [.[] | select(.NowPlayingItem)] as $s
                    | "jellyfin_streams{method=\"DirectPlay\"} \([$s[] | select(.PlayState.PlayMethod == "DirectPlay")] | length)",
                      "jellyfin_streams{method=\"DirectStream\"} \([$s[] | select(.PlayState.PlayMethod == "DirectStream")] | length)",
                      "jellyfin_streams{method=\"Transcode\"} \([$s[] | select(.PlayState.PlayMethod == "Transcode")] | length)",
                      "jellyfin_streams_paused \([$s[] | select(.PlayState.IsPaused)] | length)",
                      "jellyfin_sessions \(length)"' <<<"$sessions"
                  jf /Items/Counts | jq -r '
                    "jellyfin_library_items{type=\"movies\"} \(.MovieCount)",
                    "jellyfin_library_items{type=\"series\"} \(.SeriesCount)",
                    "jellyfin_library_items{type=\"episodes\"} \(.EpisodeCount)",
                    "jellyfin_library_items{type=\"books\"} \(.BookCount)"' || true
                else
                  echo "jellyfin_up 0"
                fi
                for gt in /sys/class/drm/card*/device/tile*/gt*; do
                  [ -r "$gt/gtidle/idle_residency_ms" ] || continue
                  name=$(cat "$gt/gtidle/name")
                  echo "xe_gt_idle_residency_ms_total{gt=\"$name\"} $(cat "$gt/gtidle/idle_residency_ms")"
                  echo "xe_gt_frequency_mhz{gt=\"$name\"} $(cat "$gt/freq0/act_freq")"
                done
              } >"$tmp"
              chmod 644 "$tmp"
              mv "$tmp" "$out"
            '';
          };
          # Jellyfin's Prometheus metrics (/metrics, scraped by lugh), switched on in its own system.xml, which it also
          # writes itself: set before each start, added if missing.
          jellyfin.preStart = ''
            f=${config.services.jellyfin.configDir}/system.xml
            if [ -f "$f" ]; then
              if ${lib.getExe pkgs.xmlstarlet} sel -t -c //EnableMetrics "$f" >/dev/null; then
                ${lib.getExe pkgs.xmlstarlet} ed -L -u //EnableMetrics -v true "$f"
              else
                ${lib.getExe pkgs.xmlstarlet} ed -L -s /ServerConfiguration -t elem -n EnableMetrics -v true "$f"
              fi
            fi
          '';
          bazarr-anime = bazarrAnime;
          bazarr.serviceConfig.EnvironmentFile = config.sops.templates."bazarr.env".path;
        }
        {
          media-subvolume = {
            description = "The media subvolume on /tank";
            wantedBy = [ "multi-user.target" ];
            unitConfig.RequiresMountsFor = "/tank";
            path = [ pkgs.bcachefs-tools ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
            };
            script = ''
              [ -d ${media} ] || bcachefs subvolume create ${media}
              chgrp media ${media}
              chmod 2775 ${media}
              for d in ${lib.concatStringsSep " " dirs}; do
                install -d -m 2775 -g media "${media}/$d"
              done
            '';
          };
        }
        (lib.genAttrs
          (
            writers
            ++ [
              "jellyfin"
              "shoko"
              "kavita"
            ]
          )
          (_: {
            requires = [ "media-subvolume.service" ];
            after = [ "media-subvolume.service" ];
            unitConfig.RequiresMountsFor = media;
          })
        )
        (lib.genAttrs writers (_: {
          serviceConfig.UMask = lib.mkForce "0002";
        }))
      ];

      sops.secrets = {
        sonarr-api-key = secret "sonarr-api-key";
        radarr-api-key = secret "radarr-api-key";
        prowlarr-api-key = secret "prowlarr-api-key";
        sonarr-anime-api-key = secret "sonarr-anime-api-key";
        radarr-anime-api-key = secret "radarr-anime-api-key";
        whisparr-api-key = secret "whisparr-api-key";
        bookshelf-api-key = secret "bookshelf-api-key";
        nzbgeek-api-key = secret "nzbgeek-api-key";
        jellyfin-api-key = secret "jellyfin-api-key";
        kavita-token-key = secret "kavita-token-key";
        sabnzbd-api-key = secret "sabnzbd-api-key" // {
          owner = config.services.sabnzbd.user;
        };
        sabnzbd-nzb-key = secret "sabnzbd-nzb-key" // {
          owner = config.services.sabnzbd.user;
        };
        newshosting-username = secret "newshosting-username" // {
          owner = config.services.sabnzbd.user;
        };
        newshosting-password = secret "newshosting-password" // {
          owner = config.services.sabnzbd.user;
        };
      };
      # The *arr apps read settings from SECTION__KEY environment variables, the API key among them, so it's known
      # here and Recyclarr can use it.
      sops.templates =
        lib.genAttrs' [ "sonarr" "radarr" "prowlarr" ] (app: {
          name = "${app}.env";
          value.content = "${lib.toUpper app}__AUTH__APIKEY=${placeholder."${app}-api-key"}\n";
        })
        // lib.genAttrs' [ "sonarr" "radarr" ] (app: {
          name = "${app}-anime.env";
          value.content = "${lib.toUpper app}__AUTH__APIKEY=${placeholder."${app}-anime-api-key"}\n";
        })
        // {
          # Bookshelf still calls itself Readarr inside, so takes Readarr's variables.
          "bookshelf.env".content =
            "READARR__AUTH__APIKEY=${placeholder.bookshelf-api-key}\nREADARR__AUTH__METHOD=External\n";
          "bazarr.env".content = bazarrEnv "sonarr" "radarr";
          "whisparr.env".content =
            "WHISPARR__AUTH__APIKEY=${placeholder.whisparr-api-key}\nWHISPARR__AUTH__METHOD=External\n";
          "bazarr-anime.env".content = bazarrEnv "sonarr-anime" "radarr-anime";
        };

      services = {
        sabnzbd = {
          enable = true;
          group = "media";
          # Writable, so SABnzbd can save what it changes itself (read-only, it logs an error every time it tries). The
          # settings below are laid over the saved file at every start, so they still win.
          allowConfigWrite = true;
          secretValues = {
            "@api_key@" = config.sops.secrets.sabnzbd-api-key.path;
            "@nzb_key@" = config.sops.secrets.sabnzbd-nzb-key.path;
            "@newshosting_username@" = config.sops.secrets.newshosting-username.path;
            "@newshosting_password@" = config.sops.secrets.newshosting-password.path;
          };
          settings = {
            misc = {
              host = "0.0.0.0";
              port = ports.sabnzbd;
              api_key = "@api_key@";
              nzb_key = "@nzb_key@";
              # SABnzbd answers only the names it knows.
              host_whitelist = "sabnzbd.gatica.one, nisaba";
              # What counts as local, which is all it answers (inet_exposure 0): lugh comes from NetBird's range.
              local_ranges = "127.0.0.0/8, 10.77.10.0/24, 100.64.0.0/10";
              download_dir = "/var/lib/sabnzbd/incomplete";
              complete_dir = "${media}/downloads/usenet/complete";
              permissions = "775";
            };
            # The Usenet provider, over TLS. The login is in sops: the repo is public.
            servers.newshosting = {
              name = "newshosting";
              displayname = "Newshosting";
              host = "news.newshosting.com";
              port = 563;
              ssl = true;
              username = "@newshosting_username@";
              password = "@newshosting_password@";
              connections = 30;
              # Unset, the module writes "None", which SABnzbd reads as a date: "expiring in 0 days".
              expire_date = "";
            };
            categories = lib.genAttrs [ "tv" "movies" "anime" "anime-movies" "books" "adult" ] (name: {
              inherit name;
              dir = name;
            });
          };
        };

        sonarr = {
          enable = true;
          group = "media";
          settings.auth.method = "External";
          environmentFiles = [ config.sops.templates."sonarr.env".path ];
        };
        radarr = {
          enable = true;
          group = "media";
          settings.auth.method = "External";
          environmentFiles = [ config.sops.templates."radarr.env".path ];
        };
        prowlarr = {
          enable = true;
          settings.auth.method = "External";
          environmentFiles = [ config.sops.templates."prowlarr.env".path ];
        };
        bazarr = {
          enable = true;
          group = "media";
          # To translate, its Whisper provider sends the first audio track, which on a dual-audio anime release is
          # often the dub (Soul Eater's French): it takes the Japanese track when there is one. The anime Bazarr is
          # the only one using Whisper (nabu's subtitle service, subtitles.nix).
          package = pkgs.bazarr.overrideAttrs (
            old:
            let
              # Python, so the indentation is spelled out (a '' string would strip it).
              indent = "                ";
              from = "${indent}sub.audio_language = eligible_languages[0] if eligible_languages else None";
              to = lib.concatStringsSep "\n" [
                "${indent}sub.audio_language = 'jpn' if 'jpn' in eligible_languages else (eligible_languages[0] if eligible_languages else None)"
                "${indent}if sub.audio_language == 'jpn' and len(video.audio_languages) > 1:"
                "${indent}    sub.force_audio_stream = next(l for l in video.audio_languages if language_mapping.get(l, l) == 'jpn')"
              ];
            in
            {
              postPatch = (old.postPatch or "") + ''
                substituteInPlace custom_libs/subliminal_patch/providers/whisperai.py \
                  --replace-fail ${lib.escapeShellArg from} ${lib.escapeShellArg to}
              '';
            }
          );
        };

        # TRaSH Guides' 1080p profiles on the main Sonarr and Radarr, their anime profile and quality definition on the
        # anime pair, synced daily. Naming follows Jellyfin's presets (the IDs in folder names).
        # Instance names must be unique across both apps (a clash is a config error, yet Recyclarr exits 0).
        recyclarr = {
          enable = true;
          configuration =
            let
              # The library is re-encoded to AV1 (media-av1.nix), which TRaSH's profiles score at -10000 to keep out of
              # downloads; at 0, Sonarr and Radarr never "upgrade" an encode away (and may grab an AV1 release).
              av1 = id: profile: [
                {
                  trash_ids = [ id ];
                  assign_scores_to = [
                    {
                      trash_id = profile;
                      score = 0;
                    }
                  ];
                }
              ];
              sonarr = port: key: definition: profile: profileExtra: {
                base_url = "http://127.0.0.1:${toString port}";
                api_key._secret = config.sops.secrets.${key}.path;
                quality_definition.type = definition;
                quality_profiles = [
                  (
                    {
                      trash_id = profile;
                      reset_unmatched_scores.enabled = true;
                    }
                    // profileExtra
                  )
                ];
                custom_formats = av1 "15a05bc7c1a36e2b57fd628f8977e2fc" profile;
                media_naming = {
                  series = "jellyfin-tvdb";
                  season = "default";
                  episodes = {
                    rename = true;
                    standard = "default";
                    daily = "default";
                    anime = "default";
                  };
                };
              };
              radarr = port: key: definition: profile: naming: {
                base_url = "http://127.0.0.1:${toString port}";
                api_key._secret = config.sops.secrets.${key}.path;
                quality_definition.type = definition;
                quality_profiles = [
                  {
                    trash_id = profile;
                    reset_unmatched_scores.enabled = true;
                  }
                ];
                custom_formats = av1 "cae4ca30163749b891686f95532519bd" profile;
                media_naming = {
                  folder = "jellyfin-tmdb";
                  movie = {
                    rename = true;
                    standard = naming;
                  };
                };
              };
            in
            {
              sonarr = {
                # WEB-1080p
                tv = sonarr ports.sonarr "sonarr-api-key" "series" "72dae194fc92bf828f32cde7744e51a1" { };
                # [Anime] Remux-1080p, but with a minimum score of 0 instead of TRaSH's 100. At 100 only groups on
                # TRaSH's tier lists qualify, and older series (Gundam, Code Geass, Initial D, Naruto) are mostly
                # released by others, which score 0: ~1,300 episodes found nothing on search (December 2026). Low
                # quality groups and dub-only releases still score -10000, tiered releases still win when both exist,
                # and the cutoff (10000) keeps upgrading to them.
                tv-anime =
                  sonarr ports.sonarr-anime "sonarr-anime-api-key" "anime" "20e0fc959f1f1704bed501f23bdae76f"
                    { min_format_score = 0; };
              };
              radarr = {
                # HD Bluray + WEB
                movies =
                  radarr ports.radarr "radarr-api-key" "movie" "d1d67249d3890e49bc12e275d989a7e9"
                    "jellyfin-tmdb";
                # [Anime] Remux-1080p, named with the audio languages and bit depth as TRaSH's anime format has them.
                movies-anime =
                  radarr ports.radarr-anime "radarr-anime-api-key" "anime" "722b624f9af1e492284c4bc842153a38"
                    "jellyfin-anime-tmdb";
              };
            };
        };

        # Transcoding on the B50 (Quick Sync), the only GPU nisaba's Linux sees: decodes everything it can, encodes
        # HEVC and AV1 for clients that take them.
        jellyfin = {
          enable = true;
          hardwareAcceleration = {
            enable = true;
            type = "qsv";
            device = "/dev/dri/renderD128";
          };
          forceEncodingConfig = true;
          transcoding = {
            enableHardwareEncoding = true;
            enableIntelLowPowerEncoding = true;
            enableToneMapping = true;
            hardwareDecodingCodecs = {
              h264 = true;
              hevc = true;
              hevc10bit = true;
              mpeg2 = true;
              vc1 = true;
              vp8 = true;
              vp9 = true;
              av1 = true;
            };
            hardwareEncodingCodecs = {
              hevc = true;
              av1 = true;
            };
          };
        };

        seerr = {
          enable = true;
          port = ports.seerr;
        };

        # Shoko identifies the anime files by hash against AniDB, for Jellyfin's anime libraries through the Shokofin
        # plugin (installed in Jellyfin, pointed at http://127.0.0.1:8111). Read-only: Sonarr Anime and Radarr Anime
        # still file everything; Shokofin shows Jellyfin AniDB's layout without moving a file. Its AniDB login is set
        # in its first-run wizard and kept in its state, out of this public repo.
        shoko.enable = true;

        # Kavita serves the books (and anything else put in its libraries) to a browser reader, OPDS apps and KOReader,
        # whose reading position it keeps per user. Read-only to the files; its covers and database stay on the NVMe.
        # Its own accounts: KOReader and OPDS use per-user keys from it, which a sign-in proxy in front would block.
        kavita = {
          enable = true;
          settings.Port = ports.kavita;
          credentials.token_key = config.sops.secrets.kavita-token-key.path;
        };
      };

      # Bookshelf, the maintained Readarr fork, with Hardcover's metadata. Not in nixpkgs: its LinuxServer-style image,
      # pinned by digest, on the host's network so it reaches SABnzbd and Prowlarr reaches it as on any other port.
      virtualisation.podman.enable = true;
      virtualisation.oci-containers.backend = "podman";
      virtualisation.oci-containers.containers.bookshelf = {
        # hardcover-v0.4.21.182, the newest on 2026-12-03.
        image = "ghcr.io/pennydreadful/bookshelf:hardcover-v0.4.21.182@sha256:67498dd5ece516867d72ee642abd6c1a66b36a135c8f7da0127109564372beb1";
        volumes = [
          "/var/lib/bookshelf:/config"
          "${media}:${media}"
        ];
        environment = {
          PUID = toString bookshelfUid;
          PGID = toString mediaGid;
          UMASK = "002";
        };
        environmentFiles = [ config.sops.templates."bookshelf.env".path ];
        extraOptions = [ "--network=host" ];
      };
      # Whisparr v3 (a Radarr fork: movies and scenes as their own items, performers and studios), into its own library.
      # Not in nixpkgs (which has v2, scenes by site): hotio's image, pinned by digest, on the host's network like
      # Bookshelf. No Recyclarr: TRaSH has no Whisparr guides.
      virtualisation.oci-containers.containers.whisparr = {
        # v3-3.6.5-release.1886, the newest on 2026-12-05.
        image = "ghcr.io/hotio/whisparr:v3-3.6.5-release.1886@sha256:073c907902c3effe672d2afc1a9c16171652fd4ec9107eb618076bc67e8205eb";
        volumes = [
          "/var/lib/whisparr:/config"
          "${media}:${media}"
        ];
        environment = {
          PUID = toString whisparrUid;
          PGID = toString mediaGid;
          UMASK = "002";
          WHISPARR__SERVER__PORT = toString ports.whisparr;
        };
        environmentFiles = [ config.sops.templates."whisparr.env".path ];
        extraOptions = [ "--network=host" ];
      };
      systemd.tmpfiles.rules = [
        "d /var/lib/bookshelf 0750 bookshelf media -"
        "d /var/lib/whisparr 0750 whisparr media -"
      ];

      # The web pages to lugh over NetBird (policy CosmosMediaProxy); Jellyfin (with its client discovery) and Kavita to
      # the home LAN too, for TVs and e-readers without NetBird.
      networking.firewall.interfaces."nb-wt0".allowedTCPPorts = builtins.attrValues ports;
      networking.firewall.extraCommands = ''
        iptables -A nixos-fw -p tcp --dport ${toString ports.jellyfin} -s 10.77.10.0/24 -j nixos-fw-accept
        iptables -A nixos-fw -p udp --dport 7359 -s 10.77.10.0/24 -j nixos-fw-accept
        iptables -A nixos-fw -p tcp --dport ${toString ports.kavita} -s 10.77.10.0/24 -j nixos-fw-accept
      '';

      systemd.timers.media-metrics = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "15s";
          AccuracySec = "1s";
        };
      };
      # node_exporter takes one textfile directory per module (the backups add theirs).
      services.prometheus.exporters.node.extraFlags = [
        "--collector.textfile.directory=/var/lib/media-metrics"
      ];

      monitor.units = [
        "sabnzbd"
        "sonarr"
        "sonarr-anime"
        "radarr"
        "radarr-anime"
        "podman-whisparr"
        "prowlarr"
        "bazarr"
        "bazarr-anime"
        "podman-bookshelf"
        "jellyfin"
        "seerr"
        "shoko"
        "kavita"
      ];

      topology.self.services = {
        jellyfin = {
          name = "Jellyfin";
          info = "Movies, TV and anime; transcodes on the B50";
          details.site.text = "jellyfin.gatica.one";
        };
        arr = {
          name = "Media downloads";
          info = "SABnzbd, Sonarr, Radarr and Bazarr (and an anime set), Whisparr, Prowlarr, Bookshelf, Recyclarr";
        };
        seerr = {
          name = "Seerr";
          info = "Requests";
          details.site.text = "seerr.gatica.one";
        };
        shoko = {
          name = "Shoko";
          info = "Anime identified against AniDB, for Jellyfin";
          details.site.text = "shoko.gatica.one";
        };
        kavita = {
          name = "Kavita";
          info = "Books: browser reader, OPDS, KOReader sync";
          details.site.text = "books.gatica.one";
        };
      };
    };

  # lugh's side: each page as <app>.gatica.one, proxied to nisaba over NetBird. Private (the owner's devices); the
  # download apps behind Pocket ID, Jellyfin and Seerr with their own accounts, as their apps sign in themselves.
  flake.modules.nixos.media-sites =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # The Jellyfin dashboard: streams and the B50 from media-metrics (node job, host nisaba), bandwidth and CPU from
      # node_exporter, requests and memory from Jellyfin's own /metrics.
      datasource = {
        type = "prometheus";
        uid = "\${datasource}";
      };
      panel =
        id: title: type: gridPos: targets: extra:
        {
          inherit
            id
            title
            type
            gridPos
            datasource
            ;
          targets = lib.imap0 (
            i: t:
            {
              inherit datasource;
              refId = builtins.elemAt [ "A" "B" "C" "D" ] i;
            }
            // t
          ) targets;
        }
        // extra;
      pos = x: y: w: h: {
        inherit
          x
          y
          w
          h
          ;
      };
      nisaba' = ''host="nisaba"'';
      dashboard = pkgs.writeText "jellyfin.json" (
        builtins.toJSON {
          title = "Jellyfin";
          uid = "jellyfin";
          tags = [ "homelab" ];
          time = {
            from = "now-24h";
            to = "now";
          };
          refresh = "30s";
          schemaVersion = 39;
          templating.list = [
            {
              name = "datasource";
              type = "datasource";
              query = "prometheus";
              label = "Data source";
            }
          ];
          panels = [
            (panel 1 "Streams now" "stat" (pos 0 0 4 5) [
              { expr = "sum(jellyfin_streams{${nisaba'}})"; }
            ] { })
            (panel 2 "Transcoding now" "stat" (pos 4 0 4 5) [
              { expr = ''sum(jellyfin_streams{${nisaba'}, method="Transcode"})''; }
            ] { })
            (panel 3 "Library" "stat" (pos 8 0 16 5) [
              {
                expr = "jellyfin_library_items{${nisaba'}}";
                legendFormat = "{{type}}";
              }
            ] { options.textMode = "value_and_name"; })
            (panel 4 "Streams by how they play" "timeseries" (pos 0 5 12 8)
              [
                {
                  expr = "sum by (method) (jellyfin_streams{${nisaba'}})";
                  legendFormat = "{{method}}";
                }
              ]
              {
                fieldConfig.defaults = {
                  unit = "short";
                  custom.stacking.mode = "normal";
                  custom.fillOpacity = 30;
                };
                description = "Direct play sends the file as it is; direct stream repackages it; transcode re-encodes it on the B50.";
              }
            )
            (panel 5 "B50 engines busy" "timeseries" (pos 12 5 12 8)
              [
                {
                  expr = "100 * (1 - rate(xe_gt_idle_residency_ms_total{${nisaba'}}[2m]) / 1000)";
                  legendFormat = "{{gt}}";
                }
              ]
              {
                fieldConfig.defaults = {
                  unit = "percent";
                  min = 0;
                  max = 100;
                };
                description = "Time not idle. gt1-mc is the media engines (decode and encode); gt0-rc is render and compute (tone mapping, scaling).";
              }
            )
            (panel 6 "nisaba sending" "timeseries" (pos 0 13 12 8)
              [
                {
                  expr = ''sum(rate(node_network_transmit_bytes_total{${nisaba'}, device=~"en.*"}[2m])) * 8'';
                  legendFormat = "LAN out";
                }
              ]
              {
                fieldConfig.defaults.unit = "bps";
                description = "Everything nisaba sends on its network port, streams included.";
              }
            )
            (panel 7 "nisaba CPU" "timeseries" (pos 12 13 12 8)
              [
                {
                  expr = ''100 * (1 - avg(rate(node_cpu_seconds_total{${nisaba'}, mode="idle"}[2m])))'';
                  legendFormat = "all cores";
                }
              ]
              {
                fieldConfig.defaults = {
                  unit = "percent";
                  min = 0;
                  max = 100;
                };
              }
            )
            (panel 8 "Jellyfin requests" "timeseries" (pos 0 21 12 8) [
              {
                expr = ''sum(rate(http_requests_received_total{job="jellyfin"}[5m]))'';
                legendFormat = "per second";
              }
              {
                expr = ''histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket{job="jellyfin"}[5m])))'';
                legendFormat = "95th percentile seconds";
              }
            ] { fieldConfig.defaults.unit = "short"; })
            (panel 9 "Jellyfin memory" "timeseries" (pos 12 21 12 8) [
              {
                expr = ''process_working_set_bytes{job="jellyfin"}'';
                legendFormat = "working set";
              }
            ] { fieldConfig.defaults.unit = "bytes"; })
          ];
        }
      );
      site =
        app: extra:
        {
          upstream = "http://${nisaba}:${toString ports.${app}}";
          shared = false;
        }
        // extra;
      # Live numbers on the media cards (Homepage widgets), fetched by lugh's Homepage straight from nisaba over
      # NetBird. The keys are in lugh.yaml (copies of nisaba's where nisaba has one), so a key changed in an app has to be
      # changed there too.
      keyed = app: type: fields: {
        inherit type fields;
        url = "http://${nisaba}:${toString ports.${app}}";
        key = "{{HOMEPAGE_VAR_${lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] app)}_KEY}}";
      };
      widgets = {
        sonarr = keyed "sonarr" "sonarr" [
          "wanted"
          "queued"
          "series"
        ];
        sonarr-anime = keyed "sonarr-anime" "sonarr" [
          "wanted"
          "queued"
          "series"
        ];
        radarr = keyed "radarr" "radarr" [
          "missing"
          "queued"
          "movies"
        ];
        radarr-anime = keyed "radarr-anime" "radarr" [
          "missing"
          "queued"
          "movies"
        ];
        # Bookshelf is a Readarr fork and answers Readarr's API.
        bookshelf = keyed "bookshelf" "readarr" [
          "wanted"
          "queued"
          "books"
        ];
        # Whisparr v3 is built on Radarr and answers Radarr's API.
        whisparr = keyed "whisparr" "radarr" [
          "missing"
          "queued"
          "movies"
        ];
        bazarr = keyed "bazarr" "bazarr" [
          "missingEpisodes"
          "missingMovies"
        ];
        bazarr-anime = keyed "bazarr-anime" "bazarr" [
          "missingEpisodes"
          "missingMovies"
        ];
        seerr = keyed "seerr" "seerr" [
          "pending"
          "processing"
          "completed"
        ];
        # Homepage has no Shoko widget: its dashboard stats, unrecognised files (ones to link by hand) among them.
        shoko = {
          type = "customapi";
          url = "http://${nisaba}:${toString ports.shoko}/api/v3/Dashboard/Stats";
          headers.apikey = "{{HOMEPAGE_VAR_SHOKO_KEY}}";
          mappings = [
            {
              field = "FileCount";
              label = "Files";
              format = "number";
            }
            {
              field = "SeriesCount";
              label = "Series";
              format = "number";
            }
            {
              field = "UnrecognizedFiles";
              label = "Unrecognised";
              format = "number";
            }
          ];
        };
        prowlarr = keyed "prowlarr" "prowlarr" [
          "numberOfGrabs"
          "numberOfQueries"
          "numberOfFailGrabs"
        ];
        sabnzbd = keyed "sabnzbd" "sabnzbd" [
          "rate"
          "queue"
          "timeleft"
        ];
        jellyfin =
          keyed "jellyfin" "jellyfin" [
            "movies"
            "series"
            "episodes"
          ]
          // {
            # What's playing now, under the counts; the counts need enableBlocks. Version 2 calls Jellyfin's current
            # paths with the key in a header: the default /emby/ paths answer 404 here, and put the key in the log.
            version = 2;
            enableBlocks = true;
            enableNowPlaying = true;
          };
      };
      download = app: name: description: healthPath: {
        name = app;
        value = site app {
          sso = true;
          inherit healthPath;
          # The sign-in bypass matches the path alone, so SABnzbd's probe (a query) needs its path opened too. Its
          # API answers nothing but the version without the key.
          ssoBypass = lib.optional (app == "sabnzbd") "/api";
          websockets = true;
          homepage = {
            inherit name description;
            group = "Downloads";
            widget = widgets.${app} or null;
            # The anime pair show as their parent's name with a small "anime" pill (homepage.nix).
            tag = if lib.hasSuffix "-anime" app then "anime" else null;
            # Bookshelf is a Readarr fork, with no icon of its own in the set; the anime pair look like their parents.
            icon =
              {
                bookshelf = "readarr.png";
                sonarr-anime = "sonarr.png";
                radarr-anime = "radarr.png";
                bazarr-anime = "bazarr.png";
              }
              .${app} or "${app}.png";
          };
        };
      };
    in
    {
      # Jellyfin's metrics, straight from nisaba over NetBird (CosmosMediaProxy has its port).
      services.prometheus.scrapeConfigs = [
        {
          job_name = "jellyfin";
          static_configs = [
            {
              targets = [ "nisaba.netbird.cloud:${toString ports.jellyfin}" ];
              labels.host = "nisaba";
            }
          ];
        }
      ];
      observability.dashboards = [
        {
          name = "jellyfin.json";
          path = dashboard;
        }
      ];

      sops.secrets = lib.genAttrs (map (app: "${app}-api-key") (builtins.attrNames widgets)) (_: {
        sopsFile = ../../secrets/lugh.yaml;
      });
      sops.templates."homepage-media.env".content = lib.concatMapStrings (app: ''
        HOMEPAGE_VAR_${lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] app)}_KEY=${
          config.sops.placeholder."${app}-api-key"
        }
      '') (builtins.attrNames widgets);
      services.homepage-dashboard.environmentFiles = [ config.sops.templates."homepage-media.env".path ];

      web.sites = {
        jellyfin = site "jellyfin" {
          healthPath = "/health";
          # Live updates and playback state over WebSockets; streams pass through as they come, and posters and
          # subtitles can be uploaded.
          websockets = true;
          extraConfig = ''
            proxy_buffering off;
            client_max_body_size 20M;
          '';
          homepage = {
            name = "Jellyfin";
            group = "Library";
            icon = "jellyfin.png";
            description = "Movies, TV and anime";
            widget = widgets.jellyfin;
          };
        };
        # Its own accounts, as e-reader apps sign in with per-user keys (media.nix, Kavita).
        books = site "kavita" {
          healthPath = "/api/health";
          # The Boox too (CosmosReaders), for OPDS and KOReader's reading-position sync away from home.
          peers = [ "boox" ];
          websockets = true;
          homepage = {
            name = "Kavita";
            group = "Library";
            icon = "kavita.png";
            description = "Books";
          };
        };
        # Signed in with Jellyfin accounts.
        seerr = site "seerr" {
          healthPath = "/api/v1/status";
          homepage = {
            name = "Seerr";
            group = "Library";
            icon = "jellyseerr.png";
            description = "Request movies and shows";
            widget = widgets.seerr;
          };
        };
      }
      // builtins.listToAttrs [
        (download "sonarr" "Sonarr" "TV series" "/ping")
        (download "sonarr-anime" "Sonarr Anime" "Anime series" "/ping")
        (download "radarr" "Radarr" "Movies" "/ping")
        (download "radarr-anime" "Radarr Anime" "Anime films" "/ping")
        (download "whisparr" "Whisparr" "Adult films and scenes" "/ping")
        (download "prowlarr" "Prowlarr" "Indexers" "/ping")
        (download "bookshelf" "Bookshelf" "Books" "/ping")
        (download "bazarr" "Bazarr" "Subtitles" "/api/system/ping")
        (download "bazarr-anime" "Bazarr Anime" "Anime subtitles" "/api/system/ping")
        (download "sabnzbd" "SABnzbd" "Usenet downloads" "/api?mode=version")
        (download "shoko" "Shoko" "Anime metadata from AniDB" "/api/v3/Init/Status")
      ];
    };
}
