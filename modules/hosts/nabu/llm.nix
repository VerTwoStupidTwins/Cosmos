# nabu's models, served through llama-swap on port 8080. Measurements: /models/benchmarks/RESULTS.md on nabu.
#
# Clients ask for a role: main on the RX 7900 XT for chats, subagents and long work alike, in Radiance (a llama-swap
# peer); helper, which names chats and reads pictures (also called vision), on one P100; transcription and speech,
# Hermes' voice, on the other, with decision, embedding and reranker beside them.
{ config, ... }:
let
  nixos = config.flake.modules.nixos;

  helpers = "/models/helpers";

  # Decision, embedding and reranker share the first P100 with transcription and speech: 6.4 GB more, 13.7 GB of its 16
  # in use. They were on the Arc Pro B50 until it went to nisaba (2026-12-03): decision and embedding are as fast here,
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
      # qwentts.cpp: Qwen3-TTS on GGML, with an OpenAI-style tts-server. Built for the P100s' compute capability only.
      qwentts =
        let
          cuda = config.gpu.nvidia.cudaPackages;
        in
        pkgs.stdenv.mkDerivation {
          pname = "qwentts-cpp";
          version = "0-unstable-2026-11-26";
          src = pkgs.fetchFromGitHub {
            owner = "ServeurpersoCom";
            repo = "qwentts.cpp";
            rev = "2edb35f87b709a070b2d5379f77e5c52a1daa585";
            fetchSubmodules = true;
            hash = "sha256-3WdKoa/1Jm61vB9eST0RoeC5ks99zBShDlZGHLTfCGA=";
          };
          nativeBuildInputs = [
            pkgs.cmake
            pkgs.ninja
            cuda.cuda_nvcc
            pkgs.autoAddDriverRunpath
          ];
          buildInputs = [
            cuda.cuda_cudart
            cuda.libcublas
            cuda.cccl
          ];
          cmakeFlags = [
            "-DGGML_CUDA=ON"
            "-DCMAKE_CUDA_ARCHITECTURES=60"
            "-DGGML_NATIVE=OFF"
            # Its libraries are found next to the programs rather than in the build folder.
            "-DCMAKE_BUILD_WITH_INSTALL_RPATH=ON"
            "-DCMAKE_INSTALL_RPATH=${placeholder "out"}/lib"
          ];
          # Its install rules don't cover the tools; take the programs and libraries from the build.
          installPhase = ''
            runHook preInstall
            mkdir -p $out/bin $out/lib
            find . -maxdepth 2 -type f -executable \( -name 'qwen-*' -o -name 'tts-*' \) -exec cp {} $out/bin/ \;
            find . -name '*.so*' -exec cp -P {} $out/lib/ \;
            runHook postInstall
          '';
        };

      voice = "/models/voice/qwen3-tts";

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
            aliases = [ "qwen4-35b" ];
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
        models = [
          "main"
          "qwen4-35b"
        ];
        # Long answers stream for many minutes; Radiance takes a minute or more to load after a restart.
        timeouts.responseHeader = 600;
      };

      # Qwen3.5 9B "The Defiant Fable" (DavidAU: Heretic-uncensored, then trained further; the plusIQ TOOLS build with
      # its MTP head, Q6_K), 2026-12-06. It replaced Gemma 4 12B (SC117's heretic QAT): on a P100 through the fork it
      # reads ~700 tokens a second against 390 and writes 68-78 against 50-80, kept 15 and 16 of 16 facts in the
      # compaction test (Gemma 14 and 15) and named all five chats, explicit ones too. It names the agent's chats and
      # does its background jobs; main compacts its own. MiniCPM5 15B-A2.5B was tried too: summaries ran to the
      # token cap and it refused explicit titles.
      # It reads pictures too, as vision: at 1024 tokens a picture as well as Gemma did (the user's handwritten note
      # 1 error in 49 words, the table 5 in 79, a styled note none) in ~2.7 s; at its default ~4,200 tokens it took
      # 15 s. 13.1 GB of the card's 16 with speech beside it.
      llm.models.helper = {
        backend = "cuda";
        aliases = [ "defiant-fable-9b" ];
        args =
          let
            dir = "${helpers}/defiant-fable-9b";
          in
          [
            "-m ${dir}/Qwen3.5-9B-The-Defiant-Fable-Uncnr-Heretic-plusIQ-TOOLS-NEO-MAX-MTP-Q6_K.gguf"
            # The second P100 in PCI order; the first transcribes and speaks.
            "-dev CUDA1"
            "-ngl 99"
            "-fa on"
            # Shared by two slots, so a title needn't wait for another job.
            "-c 96000"
            "-np 2"
            "--kv-unified"
            "-ctk q8_0 -ctv q8_0"
            # Its own MTP head drafts two tokens at a time.
            "--spec-type draft-mtp"
            "--spec-draft-n-max 2"
            "--mmproj ${dir}/mmproj-F16.gguf"
            "--image-max-tokens 1024"
            "--jinja"
            # Steady sampling for background jobs; it doesn't think (the helper test ran without it).
            "--temp 0.3 --top-p 0.95"
          ];
        requestDefaults = {
          helper.chat_template_kwargs.enable_thinking = false;
          vision.chat_template_kwargs.enable_thinking = false;
        };
      };

      # Hermes' voice: Qwen3-TTS 1.7B Base (Q8) on the first P100 beside transcription, cloning a voice designed with
      # the VoiceDesign model ("woman around forty-eight, gentle warm mid-low voice, light British accent, composed,
      # crisp, a senior infrastructure engineer"; voices/female-b.*, 2026-11-26). Speaks about 1.1-1.7x faster than real time alone;
      # 2.9 GB. It left the helper's card, where each slowed the other down when both were busy (RESULTS.md).
      # tts-server answers only in WAV or PCM and forgets voices when it stops, so speech.py starts it, registers the
      # voices and encodes the mp3 or Opus Hermes asks for.
      llm.models.speech = {
        command = lib.concatStringsSep " " [
          "${pkgs.python3.interpreter} ${./speech.py}"
          "--port \${PORT}"
          "--voices ${voice}/voices"
          "--voice female-b"
          "--"
          (lib.getExe' qwentts "tts-server")
          "--model ${voice}/qwen-talker-1.7b-base-Q8_0.gguf"
          "--codec ${voice}/qwen-tokenizer-12hz-Q8_0.gguf"
          "--device CUDA0"
          "--alias speech"
          "--lang English"
        ];
        path = [ pkgs.ffmpeg-headless ];
        inherit (config.llama.backends.cuda) env units;
        # The adapter listens only once the voices are registered.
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
