# modules/features/media/setup.nix
{ config, ... }:
let
  inherit (config.cosmos.media) ports;
  media = config.cosmos.media.root;
in
{
  flake.modules.nixos.media = { config, pkgs, ... }: {
    # Wires the apps together through their APIs at every start, adding only what's missing (by name or path), so
    # changes made in the web pages stay: NZBgeek in Prowlarr, Prowlarr's link to each app, SABnzbd as each app's
    # download client with its category, and each app's root folder. The category alone is also corrected on a
    # client that exists: two apps sharing one each see the other's downloads as their own, and block them.
    systemd.services.media-setup = {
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
  };
}
