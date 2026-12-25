# modules/hosts/nisaba/subtitles.nix
# Bazarr needs multilingual recognition and language detection. Hermes' smaller English model cannot do either.
{
  hosts.nisaba =
    { lib, pkgs, ... }:
    let
      # ggerganov's whisper.cpp conversion on Hugging Face, the same weights formerly served on Nabu.
      large = pkgs.fetchurl {
        url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3.bin";
        sha256 = "64d182b440b98d5203c4f9bd541544d84c605196c4f7b845dfa11fb23594d1e2";
      };
      whisperPort = "9011";
    in
    {
      systemd.services.subtitle-whisper = {
        description = "Multilingual Whisper for Bazarr on the Arc Pro B50";
        wantedBy = [ "multi-user.target" ];
        # Exclude the software Vulkan device, which would compete with the NAS on CPU.
        environment.VK_DRIVER_FILES = "/run/opengl-driver/share/vulkan/icd.d/intel_icd.x86_64.json";
        serviceConfig = {
          ExecStart = lib.concatStringsSep " " [
            (lib.getExe' pkgs.whisper-cpp-vulkan "whisper-server")
            "--host 127.0.0.1 --port ${whisperPort} --device 0"
            "-m ${large} --language auto --inference-path /v1/audio/transcriptions"
          ];
          DynamicUser = true;
          SupplementaryGroups = [ "render" ];
          Restart = "on-failure";
          PrivateTmp = true;
          ProtectHome = true;
          NoNewPrivileges = true;
        };
      };

      systemd.services.subtitles = {
        description = "Bazarr subtitle fallback with local Whisper and remote translation";
        after = [
          "subtitle-whisper.service"
          "network-online.target"
        ];
        wants = [
          "subtitle-whisper.service"
          "network-online.target"
        ];
        wantedBy = [ "multi-user.target" ];
        # Split at pauses so Whisper cannot loop through the rest of an episode.
        path = [ pkgs.ffmpeg-headless ];
        serviceConfig = {
          ExecStart = lib.concatStringsSep " " [
            "${pkgs.python3.interpreter} ${../nabu/subtitles.py}"
            "--whisper http://127.0.0.1:${whisperPort}"
            "--translator http://nabu.netbird.cloud:9000/translate"
          ];
          DynamicUser = true;
          Restart = "on-failure";
          PrivateTmp = true;
          ProtectHome = true;
          NoNewPrivileges = true;
        };
      };
      monitor.units = [
        "subtitle-whisper"
        "subtitles"
      ];
    };
}
