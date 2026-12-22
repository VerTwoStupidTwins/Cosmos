# Subtitles made from nabu's models, for the anime Bazarr on nisaba: its Whisper provider, used as a fallback when no
# subtitle site has the episode (subtitles.py). Whisper large-v3 writes down the speech, main translates it into
# English with the series' character names; about three minutes for a 24-minute episode (Soul Eater, 2026-12-07).
# Reached from nisaba over NetBird (CosmosSubtitles); Bazarr's settings are in media/server.nix.
{
  hosts.nabu =
    { lib, pkgs, ... }:
    let
      port = 9000;
    in
    {
      systemd.services.subtitles = {
        description = "Subtitles for Bazarr from Whisper and main";
        after = [
          "network-online.target"
          "llama-swap.service"
        ];
        wants = [ "network-online.target" ];
        wantedBy = [ "multi-user.target" ];
        # Cuts the audio at pauses (silencedetect).
        path = [ pkgs.ffmpeg-headless ];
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
