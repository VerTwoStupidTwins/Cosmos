# modules/features/media.nix
# Movies, TV, anime and books on nisaba: SABnzbd downloads from Usenet; Sonarr (TV), Radarr (movies), a second Sonarr
# and Radarr for anime, Bookshelf (books) and Bazarr (subtitles, for the main pair: it takes one of each) find, fetch and
# file them; Prowlarr keeps the indexers for all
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
# Wired by hand in the web pages once (their databases keep it): Prowlarr's indexers and its apps (Sonarr, Radarr,
# Bookshelf, the anime pair), each app's download client (SABnzbd, category tv, movies, anime or books) and root folders, Jellyfin's
# libraries, Seerr's link to Jellyfin, Sonarr and Radarr.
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
    sabnzbd = 8080;
    bookshelf = 8787;
    jellyfin = 8096;
    seerr = 5055;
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

      bookshelfUid = 2701;
      mediaGid = 2700;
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
          radarr-anime = anime "radarr" "Radarr";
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
        (lib.genAttrs (writers ++ [ "jellyfin" ]) (_: {
          requires = [ "media-subvolume.service" ];
          after = [ "media-subvolume.service" ];
          unitConfig.RequiresMountsFor = media;
        }))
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
        });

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
                main = sonarr ports.sonarr "sonarr-api-key" "series" "72dae194fc92bf828f32cde7744e51a1";
                # [Anime] Remux-1080p
                anime = sonarr ports.sonarr-anime "sonarr-anime-api-key" "anime" "20e0fc959f1f1704bed501f23bdae76f";
              };
              radarr = {
                # HD Bluray + WEB
                main =
                  radarr ports.radarr "radarr-api-key" "movie" "d1d67249d3890e49bc12e275d989a7e9"
                    "jellyfin-tmdb";
                # [Anime] Remux-1080p, named with the audio languages and bit depth as TRaSH's anime format has them.
                anime =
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
        "podman-bookshelf"
        "jellyfin"
        "seerr"
      ];

      topology.self.services = {
        jellyfin = {
          name = "Jellyfin";
          info = "Movies, TV and anime; transcodes on the B50";
          details.site.text = "jellyfin.gatica.one";
        };
        arr = {
          name = "Media downloads";
          info = "SABnzbd, Sonarr and Radarr (and an anime pair), Prowlarr, Bazarr, Bookshelf, Recyclarr";
        };
        seerr = {
          name = "Seerr";
          info = "Requests";
          details.site.text = "seerr.gatica.one";
        };
      };
    };

  # lugh's side: each page as <app>.gatica.one, proxied to nisaba over NetBird. Private (the owner's devices); the
  # download apps behind Pocket ID, Jellyfin and Seerr with their own accounts, as their apps sign in themselves.
  flake.modules.nixos.media-sites =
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
        (download "sabnzbd" "SABnzbd" "Usenet downloads" "/sabnzbd/api")
      ];
    };
}
