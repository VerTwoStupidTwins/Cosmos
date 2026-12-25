# modules/hosts/nabu/llm.nix
# Radiance shares Qwen4 across chat, helper and vision. Speech runs on CPU.
# Measurements live in /models/benchmarks/RESULTS.md on nabu.
{ config, ... }:
let
  nixos = config.flake.modules.nixos;

  # Memory, notes and editors still request these roles. Both servers must accept the same names.
  mainAliases = [
    "qwen4-35b"
    "helper"
    "vision"
  ];

  helpers = "/models/helpers";

  # Decision, embedding and reranker share the first P100 with transcription.
  # They were on the Arc Pro B50 until it went to nisaba (2026-12-03): decision and embedding are as fast here,
  # the reranker 1.4-2x slower (notes search 4.1 s against 2.9, memory recall 0.6 s against 0.3; RESULTS.md).
  aux = [
    "-dev CUDA0"
    "-ngl 99"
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

      # whisper.cpp takes its compute library from llama-cpp, so both are built for CUDA here. One of llama.cpp's tests
      # (test-llama-mmap) fails in the build sandbox.
      whisperCuda = pkgs.whisper-cpp.override {
        cudaSupport = true;
        inherit (config.gpu.nvidia) cudaPackages;
        llama-cpp = pkgs.llama-cpp.overrideAttrs { doCheck = false; };
      };
    in
    {
      imports = [
        nixos.llm-swap
        nixos.radiance
      ];

      # Hermes on lugh thinks with these models (modules/features/hermes/models.nix).
      llm.openOnMesh = true;

      # main: Qwen4 35B-A3B, OpenUncensored's rank-2 ablation as davetha's Radiance IQ4R-V4 container (GPTQ-fitted 4-bit
      # experts, MTP head and vision kept), in Radiance on the 7900 XT (2026-12-15). It replaced IsValorum's NanoPlus V3
      # on llama.cpp: about 5,300 tokens a second read against 2,070 (the same at 147K), 163-181 written against 93-112,
      # and 287 a second together over eight requests at once; the agent tasks in 143 s against ~590 (10 of 12 against
      # 12, the misses the hardest task, which most models fail), tools 18 of 18 with 5 and 55, the long-session test,
      # no refusals, and every picture test better than the helper's. Strata 0.2.32 was tried the same day: its best
      # read 3,400 and wrote up to 150.
      # Tuned the same day (RESULTS.md, "Radiance tuning"); each setting below is the best of what was tried:
      radiance = {
        enable = true;
        settings = {
          # A little more of the card for experts; it cost nothing measurable.
          memory.gpu-headroom-mib = 256;
          models.main = {
            model = "/models/qwen4-35b-radiance-unc/qwen4-35b-a3b-uncensored-iq4r-v4.rad";
            aliases = mainAliases;
            tp = 1;
            kv-cache-dtype = "i8";
            # Any request can reach the model's full 262K; the cache is shared, about one full-length conversation.
            # At this length the context, not the number of sequences, decides how much of the experts fits the card
            # (48%), so eight at once cost a single request nothing measurable.
            max-model-len = 262144;
            max-num-seqs = 8;
            # Its MTP head drafts two tokens: +55% writing over none; three, or an adaptive window, were no faster.
            num-speculative-tokens = 2;
            # davetha's config had checkpoint-slots 0, which turns off the snapshots of the 30 recurrent layers that
            # resuming a prompt needs, so every turn read the whole conversation again. Left at auto, with 8 GiB of RAM
            # for cached prompts, a repeated 21K prompt reads 501 new tokens.
            prefix-cache-mib = 8192;
            # Experts that miss the card wait in 8 GiB of pinned RAM: without it 2.9 GiB of them would be read from the
            # disk, and the model didn't fit the 20 GB card at all.
            host-pool-mib = 8192;
            # The vision encoder in RAM: pictures read the same and as fast as with it on the card, and its 850 MiB of
            # VRAM stay with the experts.
            vision-tower-placement = "ram";
            # The model's sampling, with the presence penalty the Qwen preset pairs it with against endless
            # repetition: without it, on llama.cpp, a Blender task at xhigh thought in circles for 11 minutes on its
            # first step (2026-12-13). Radiance, like llama.cpp, applies it over the last 64 tokens only, so text quoted
            # from earlier in the context isn't penalised. A request that sets its own value (the code profile) wins.
            temp = 1.0;
            top-p = 0.95;
            top-k = 20;
            min-p = 0;
            presence-penalty = 1.5;
          };
        };
      };
      llm.peers.radiance = {
        proxy = "http://127.0.0.1:${toString config.radiance.port}";
        models = [ "main" ] ++ mainAliases;
        # Long answers stream for many minutes; Radiance takes a minute or more to load after a restart.
        timeouts.responseHeader = 600;
      };

      # On eight CPU threads Emma produced a seven-second reply in 1.3 seconds, freeing the P100 for other work.
      llm.models.speech = {
        command = "${speech}/bin/speech --port \${PORT}";
        checkEndpoint = "/v1/models";
      };

      # Whisper large-v3 (f16) through whisper.cpp's CUDA build on the free P100 (2026-11-26): 1 word wrong in 166 across
      # clean and noisy clips, against 3 for large-v3-turbo on the B50, and 0.7-0.8 s a clip against 1.1-1.5; 4.3 GB.
      # Qwen3-ASR-1.7B also made 1 mistake, but prefixes its transcripts with a language tag and won't read Ogg.
      llm.models.transcription = {
        command = lib.concatStringsSep " " [
          (lib.getExe' whisperCuda "whisper-server")
          "--host 127.0.0.1"
          "--port \${PORT}"
          # whisper.cpp takes a device's number alone: the first P100 in PCI order (CUDA_DEVICE_ORDER).
          "--device 0"
          "-m ${helpers}/whisper-large-v3/ggml-large-v3.bin"
          "--language en"
          "--inference-path /v1/audio/transcriptions"
          # Telegram sends voice messages as Ogg, which whisper-server reads only after converting with ffmpeg.
          "--convert"
        ];
        path = [ pkgs.ffmpeg-headless ];
        inherit (config.llama.backends.cuda) env units;
        checkEndpoint = "/";
      };

      # Liquid's d1-2B judges flagged commands for Hermes through /v1/systemone, in one pass and about 80 ms. Four
      # thousand tokens hold any command; its context and batch at lugh's 8192 and 4096 took memory the helper needed.
      llm.models.decision = {
        backend = "cuda";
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
        backend = "cuda";
        aliases = [ "embeddinggemma-2" ];
        args = aux ++ [
          "-m ${helpers}/embeddinggemma-2/embeddinggemma-2-Q8_0.gguf"
          "--mmproj ${helpers}/embeddinggemma-2/mmproj-embeddinggemma-2-BF16.gguf"
          "--embedding"
          "-c 8192"
          "-np 1"
          # A whole text must fit in one batch, and a text can be up to 8192 tokens.
          "-b 8192 -ub 8192"
        ];
      };

      # Orders memory and wiki search results: the right section first for 16 of 17 questions, 1.6 s for 19 sections.
      # Qwen3-VL-Reranker-2B got all 17 and ranks pictures, but took twice the time and memory.
      llm.models.reranker = {
        backend = "cuda";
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
