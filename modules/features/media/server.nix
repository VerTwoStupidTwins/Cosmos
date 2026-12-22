# modules/features/media/server.nix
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
# lugh fronts the web pages as <app>.gatica.one (sites.nix): Jellyfin and Seerr with their own sign-in, the rest
# behind Pocket ID, since they're set to trust the proxy (auth.method External). Jellyfin also answers the home LAN on
# 8096, for TVs and devices without NetBird.
#
# Wired by setup.nix: NZBgeek in Prowlarr, Prowlarr's link to each app, SABnzbd as each app's download client,
# each app's root folder. By hand in the web pages once (their databases keep it): Jellyfin's libraries, Seerr's link
# to Jellyfin, Sonarr and Radarr. Bazarr's links are set here (bazarrEnv); its languages and providers in its page.
{ config, ... }:
let
  inherit (config.cosmos.media) ports;
  media = config.cosmos.media.root;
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
        sopsFile = ../../../secrets/nisaba.yaml;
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

      # The web pages to lugh over NetBird (policy CosmosMediaProxy); Jellyfin (with its client discovery) to the home LAN
      # too, for TVs without NetBird.
      networking.firewall.interfaces."nb-wt0".allowedTCPPorts = builtins.attrValues ports;
      networking.firewall.extraCommands = ''
        iptables -A nixos-fw -p tcp --dport ${toString ports.jellyfin} -s 10.77.10.0/24 -j nixos-fw-accept
        iptables -A nixos-fw -p udp --dport 7359 -s 10.77.10.0/24 -j nixos-fw-accept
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
      };
    };
}
