# modules/features/media/settings.nix
# Both hosts need the same ports even when evaluated independently.
{ lib, ... }:
{
  options.cosmos.media = {
    root = lib.mkOption {
      type = lib.types.str;
      default = "/tank/media";
    };
    ports = lib.mkOption {
      type = lib.types.attrsOf lib.types.port;
      default = {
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
        whisparr = 6969;
      };
    };
  };
}
