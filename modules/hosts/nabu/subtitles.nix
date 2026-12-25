# modules/hosts/nabu/subtitles.nix
# Nisaba transcribes locally. The existing CosmosSubtitles policy lets it send only the text to Nabu's
# translator without granting the NAS access to the general model API.
{
  hosts.nabu =
    { lib, pkgs, ... }:
    let
      port = 9000;
    in
    {
      systemd.services.subtitles = {
        description = "Translate subtitle lines for Bazarr with main";
        after = [
          "network-online.target"
          "llama-swap.service"
        ];
        wants = [ "network-online.target" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          # On every address, as llama-swap: the firewall opens the port on nb-wt0 only.
          ExecStart = lib.concatStringsSep " " [
            "${pkgs.python3.interpreter} ${./subtitles.py}"
            "--listen 0.0.0.0"
            "--port ${toString port}"
            "--state /var/lib/subtitles"
            # "Japanese = English" lines for names and attacks the translation gets wrong, one file per series.
            "--terms ${./subtitle-terms}"
          ];
          DynamicUser = true;
          # AniList's character names, cached a month.
          StateDirectory = "subtitles";
          Restart = "on-failure";
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
        };
      };

      networking.firewall.interfaces."nb-wt0".allowedTCPPorts = [ port ];

      monitor.units = [ "subtitles" ];
    };
}
