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
        "downloads/usenet/complete/books"
        "library"
        "library/movies"
        "library/tv"
        "library/anime-tv"
        "library/anime-movies"
        "library/books"
      ];

      # The services that write to /tank/media: in group media, files group-writable, and never before the subvolume is
      # there (with /tank missing they'd write into the empty mount point on the root filesystem).
      writers = [
        "sonarr"
        "sonarr-anime"
        "radarr"
        "radarr-anime"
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
      mediaGid = 2700;
      # Wires the apps together through their APIs at every start, adding only what's missing (by name or path), so
      # changes made in the web pages stay: NZBgeek in Prowlarr, Prowlarr's link to each app, SABnzbd as each app's
      # download client with its category, and each app's root folder.
      mediaSetup = {
        description = "Wire the media apps together";
        wantedBy = [ "multi-user.target" ];
        after = [
          "sabnzbd.service"
          "sonarr.service"
          "sonarr-anime.service"
          "radarr.service"
          "radarr-anime.service"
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
          app ${toString ports.radarr-anime} radarr-anime v3 anime ${media}/library/anime-movies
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
        bookshelf-api-key = secret "bookshelf-api-key";
        nzbgeek-api-key = secret "nzbgeek-api-key";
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
            categories = lib.genAttrs [ "tv" "movies" "anime" "books" ] (name: {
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
        };

        # TRaSH Guides' 1080p profiles on the main Sonarr and Radarr, their anime profile and quality definition on the
        # anime pair, synced daily. Naming follows Jellyfin's presets (the IDs in folder names).
        # Instance names must be unique across both apps (a clash is a config error, yet Recyclarr exits 0).
        recyclarr = {
          enable = true;
          configuration =
            let
              sonarr = port: key: definition: profile: {
                base_url = "http://127.0.0.1:${toString port}";
                api_key._secret = config.sops.secrets.${key}.path;
                quality_definition.type = definition;
                quality_profiles = [
                  {
                    trash_id = profile;
                    reset_unmatched_scores.enabled = true;
                  }
                ];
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
                tv = sonarr ports.sonarr "sonarr-api-key" "series" "72dae194fc92bf828f32cde7744e51a1";
                # [Anime] Remux-1080p
                tv-anime =
                  sonarr ports.sonarr-anime "sonarr-anime-api-key" "anime"
                    "20e0fc959f1f1704bed501f23bdae76f";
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
      systemd.tmpfiles.rules = [ "d /var/lib/bookshelf 0750 bookshelf media -" ];

      # The web pages to lugh over NetBird (policy CosmosMediaProxy); Jellyfin to the home LAN too, with its client
      # discovery.
      networking.firewall.interfaces."nb-wt0".allowedTCPPorts = builtins.attrValues ports;
      networking.firewall.extraCommands = ''
        iptables -A nixos-fw -p tcp --dport ${toString ports.jellyfin} -s 10.77.10.0/24 -j nixos-fw-accept
        iptables -A nixos-fw -p udp --dport 7359 -s 10.77.10.0/24 -j nixos-fw-accept
      '';

      monitor.units = [
        "sabnzbd"
        "sonarr"
        "sonarr-anime"
        "radarr"
        "radarr-anime"
        "prowlarr"
        "bazarr"
        "bazarr-anime"
        "podman-bookshelf"
        "jellyfin"
        "seerr"
        "shoko"
      ];

      topology.self.services = {
        jellyfin = {
          name = "Jellyfin";
          info = "Movies, TV and anime; transcodes on the B50";
          details.site.text = "jellyfin.gatica.one";
        };
        arr = {
          name = "Media downloads";
          info = "SABnzbd, Sonarr, Radarr and Bazarr (and an anime set), Prowlarr, Bookshelf, Recyclarr";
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
      };
    };

  # lugh's side: each page as <app>.gatica.one, proxied to nisaba over NetBird. Private (the owner's devices); the
  # download apps behind Pocket ID, Jellyfin and Seerr with their own accounts, as their apps sign in themselves.
  flake.modules.nixos.media-sites =
    { lib, ... }:
    let
      site =
        app: extra:
        {
          upstream = "http://${nisaba}:${toString ports.${app}}";
          shared = false;
        }
        // extra;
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
            group = "Media";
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
            group = "Media";
            icon = "jellyfin.png";
            description = "Movies, TV and anime";
          };
        };
        # Signed in with Jellyfin accounts.
        seerr = site "seerr" {
          healthPath = "/api/v1/status";
          homepage = {
            name = "Seerr";
            group = "Media";
            icon = "jellyseerr.png";
            description = "Request movies and shows";
          };
        };
      }
      // builtins.listToAttrs [
        (download "sonarr" "Sonarr" "TV series" "/ping")
        (download "sonarr-anime" "Sonarr Anime" "Anime series" "/ping")
        (download "radarr" "Radarr" "Movies" "/ping")
        (download "radarr-anime" "Radarr Anime" "Anime films" "/ping")
        (download "prowlarr" "Prowlarr" "Indexers" "/ping")
        (download "bookshelf" "Bookshelf" "Books" "/ping")
        (download "bazarr" "Bazarr" "Subtitles" "/api/system/ping")
        (download "bazarr-anime" "Bazarr Anime" "Anime subtitles" "/api/system/ping")
        (download "sabnzbd" "SABnzbd" "Usenet downloads" "/api?mode=version")
        (download "shoko" "Shoko" "Anime metadata from AniDB" "/api/v3/Init/Status")
      ];
    };
}
