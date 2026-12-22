# modules/features/media/setup.nix
{ config, ... }:
let
  inherit (config.cosmos.media) ports;
  values = ports // {
    media = config.cosmos.media.root;
  };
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
      script = builtins.replaceStrings (map (name: "@${name}@") (
        builtins.attrNames values
      )) (map toString (builtins.attrValues values)) (builtins.readFile ./setup.sh);
    };
  };
}
