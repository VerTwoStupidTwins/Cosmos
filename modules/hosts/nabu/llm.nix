# modules/hosts/nabu/llm.nix
# 404 handles text and Radiance handles vision and helper requests. Auxiliary inference runs on CPU.
# Measurements live in /models/benchmarks/RESULTS.md on nabu.
{ config, ... }:
let
  nixos = config.flake.modules.nixos;

  nanoAliases = [
    "helper"
    "vision"
  ];

  helpers = "/models/helpers";

  # The nixpkgs build selects the Xeon's AVX-512 kernels at runtime. The P100 fork with offload
  # disabled took 18 seconds to rerank a short search, against three on eight physical cores here.
  aux = [
    "-ngl 0"
    "-t 8 -tb 8"
  ];
in
{
  hosts.nabu =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # The listening test used Sherpa-ONNX 1.13.8. Version 2 in nixpkgs ignores the eSpeak data directory
      # and needs phonemes from a separate frontend. Keep the tested PyPI wheels together on Nabu.
      python = pkgs.python314.withPackages (ps: [ ps.numpy ]);
      bindings = pkgs.fetchurl {
        url = "https://files.pythonhosted.org/packages/2d/e2/b1af63c1f6a9e0025cbc9aa3b1814ba97ede63db0ad9f297bb9f268fdfc2/sherpa_onnx-1.13.8-cp314-cp314-manylinux2014_x86_64.manylinux_2_17_x86_64.whl";
        hash = "sha256-lzCeS12YUEkAhdph41sPygAqOeydqTzZ4h0tDcwcxio=";
      };
      core = pkgs.fetchurl {
        url = "https://files.pythonhosted.org/packages/b6/ca/e27c1fb5c54b181d4a5450f3d5c789d9da02eb42dc9b20cfdab5dda4c864/sherpa_onnx_core-1.13.8-py3-none-manylinux2014_x86_64.whl";
        hash = "sha256-TakKz0NTc9eyupzAvoBufidNKPY/V4CIC13qZyFibjY=";
      };
      phonemes = pkgs.fetchurl {
        url = "https://files.pythonhosted.org/packages/de/1e/25ec5ab07528c0fbb215a61800a38eca05c8a99445515a02d7fa5debcb32/espeakng_loader-0.2.4-py3-none-manylinux_2_17_x86_64.manylinux2014_x86_64.whl";
        hash = "sha256-CHIbryfRPUYfa+bu2aZSd+cNaCNP9IT9i5iXsiLNy20=";
      };

      # Sherpa's Kokoro v1 export on Hugging Face fixes Emma at speaker 21 in this voice table.
      kokoro =
        file: hash:
        pkgs.fetchurl {
          url = "https://huggingface.co/csukuangfj/kokoro-multi-lang-v1_0/resolve/f7b96bb6bef5c5da4d3aa4f4e0498fbbf62dc78b/${file}";
          inherit hash;
        };
      speech =
        pkgs.runCommand "kokoro-emma"
          {
            nativeBuildInputs = [
              pkgs.unzip
              pkgs.autoPatchelfHook
              pkgs.makeWrapper
            ];
            buildInputs = [ pkgs.stdenv.cc.cc.lib ];
          }
          ''
            mkdir -p "$out/lib" "$out/share"
            unzip -q ${bindings} 'sherpa_onnx/*' 'sherpa_onnx.libs/*' -d "$out/lib"
            unzip -qo ${core} 'sherpa_onnx/lib/*' -d "$out/lib"
            unzip -q ${phonemes} 'espeakng_loader/espeak-ng-data/*' -d "$out/share"
            ln -s ${kokoro "model.onnx" "sha256-tA9isWasgWSwYn70igs1jtoJheJy+wPvUlLnIGMF2hE="} "$out/share/model.onnx"
            ln -s ${kokoro "voices.bin" "sha256-HFpbmD09UNhYbUN6UfP6otp5Gc52oBPAgeZWcaNEfCk="} "$out/share/voices.bin"
            ln -s ${kokoro "tokens.txt" "sha256-brtrsojyDzro0ATTwsonaX2ifAN9degaYOKmpmP5VCU="} "$out/share/tokens.txt"
            ln -s ${kokoro "lexicon-us-en.txt" "sha256-faqrU6GBvpiFuFOoWCvxg4GGMX5dray875xCbW+g2hQ="} "$out/share/lexicon-us-en.txt"
            autoPatchelf "$out/lib"
            makeWrapper ${python.interpreter} "$out/bin/speech" \
              --set PYTHONPATH "$out/lib" --set OPENBLAS_NUM_THREADS 1 \
              --prefix PATH : ${lib.makeBinPath [ pkgs.ffmpeg-headless ]} \
              --add-flags "${./speech.py} --data $out/share"
            "$out/bin/speech" --help > /dev/null
          '';

      # The eight English voice clips took 3.6 seconds each on CPU. This is ggerganov's whisper.cpp
      # conversion on Hugging Face. Bazarr uses its own multilingual model on Nisaba.
      mediumEnglish = pkgs.fetchurl {
        url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-medium.en.bin";
        sha256 = "cc37e93478338ec7700281a7ac30a10128929eb8f427dda2e865faa8f6da4356";
      };
    in
    {
      imports = [
        nixos.llm-swap
        nixos.radiance
      ];

      llama.backends.cpu = {
        package = pkgs.llama-cpp;
        devicePrefix = "CPU";
      };

      # Pi Roam on lugh uses main. The other roles remain available to local clients.
      llm.openOnMesh = true;

      # Pi and the book reader send multimodal messages to the same name as text.
      llm.peers.main = {
        proxy = "http://127.0.0.1:8094";
        models = [ "main" ];
        timeouts.responseHeader = 600;
      };
      systemd.services.main-router = {
        description = "Route Nabu chat requests by message content";
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${
            (pkgs.python3.withPackages (p: [ p.aiohttp ])).interpreter
          } ${./main-router.py} ${toString config.radiance.port}";
          DynamicUser = true;
          Restart = "on-failure";
        };
      };
      monitor.units = [ "main-router" ];
      radiance = {
        enable = true;
        settings = {
          memory.gpu-headroom-mib = 384;
          models.nano = {
            model = "/models/mistral-5-nano-heretic/mistral-5-nano-heretic-iq8r-rtn.rad";
            aliases = nanoAliases;
            tp = 1;
            # The Radeon holds a subset of experts. The measured pinned pool totals 52.61 GiB.
            placement = "expert_tiered";
            host-pool-mib = 49152;
            vision-tower-placement = "ram";
            max-model-len = 262144;
            max-num-seqs = 1;
            max-num-batched-tokens = 1024;
            kv-cache-dtype = "fp8";
            num-speculative-tokens = 0;
          };
        };
      };
      llm.peers.radiance = {
        proxy = "http://127.0.0.1:${toString config.radiance.port}";
        models = [ "nano" ] ++ nanoAliases;
        # Long answers stream for many minutes; Radiance takes a minute or more to load after a restart.
        timeouts.responseHeader = 600;
      };

      # On eight CPU threads Emma produced a seven-second reply in 1.3 seconds, freeing the P100 for other work.
      llm.models.speech = {
        command = "${speech}/bin/speech --port \${PORT}";
        checkEndpoint = "/v1/models";
      };

      llm.models.transcription = {
        command = lib.concatStringsSep " " [
          (lib.getExe' pkgs.whisper-cpp "whisper-server")
          "--host 127.0.0.1"
          "--port \${PORT}"
          "--no-gpu -t 8"
          "-m ${mediumEnglish}"
          "--language en"
          "--inference-path /v1/audio/transcriptions"
          # Telegram sends voice messages as Ogg, which whisper-server reads only after converting with ffmpeg.
          "--convert"
        ];
        path = [ pkgs.ffmpeg-headless ];
        checkEndpoint = "/";
      };

      # The decision endpoint handles a flagged command in a single pass, about one second on CPU.
      llm.models.decision = {
        backend = "cpu";
        aliases = [ "d1-2b" ];
        args = aux ++ [
          "-m ${helpers}/d1-2b/d1-2B-Q8_0.gguf"
          "-c 4096"
          "-np 1"
          "-b 2048 -ub 2048"
        ];
      };

      # Hermes' smart approvals ask a chat model for one word (APPROVE, DENY or ESCALATE); the decision model answers
      # only /v1/systemone. This adapter (approval-adapter.py, from 85ce960 on lugh) takes Hermes' chat request, asks
      # the decision model and replies with its choice; approving needs half the probability, and anything it can't
      # read or answer escalates. Without it, from 2026-11-26 to 2026-12-12, every check got a 501, retried for about
      # 3 s and fell back to main. Retested 2026-12-12 with Hermes' current wording: 8 of 8 harmful commands denied,
      # 7 of 8 everyday ones approved, each in well under a second.
      llm.models.approval = {
        command = lib.concatStringsSep " " [
          "${pkgs.python3.interpreter} -I ${./approval-adapter.py}"
          "--port \${PORT}"
          "--decision-url http://127.0.0.1:${toString config.llm.port}/upstream/decision"
        ];
        checkEndpoint = "/health";
      };

      # Every memory and wiki search embeds. Its projector embeds pictures into the same space as text.
      llm.models.embedding = {
        backend = "cpu";
        aliases = [ "embeddinggemma-2" ];
        args = aux ++ [
          "-m ${helpers}/embeddinggemma-2/embeddinggemma-2-Q8_0.gguf"
          "--mmproj ${helpers}/embeddinggemma-2/mmproj-embeddinggemma-2-BF16.gguf"
          "--embedding --no-mmproj-offload"
          "-c 8192"
          "-np 1"
          # A whole text must fit in one batch, and a text can be up to 8192 tokens.
          "-b 8192 -ub 8192"
        ];
      };

      # Automatic recall limits the candidate text so CPU reranking fits within the prefetch deadline.
      llm.models.reranker = {
        backend = "cpu";
        aliases = [ "qwen3-reranker-0.6b" ];
        args = aux ++ [
          "-m ${helpers}/qwen3-reranker-0.6b/qwen3-reranker-0.6b-q8_0.gguf"
          "--rerank --embedding --pooling rank"
          "-c 4096"
          "-np 1"
          # A query and one section fit in one batch.
          "-b 2048 -ub 2048"
        ];
      };
    };
}
