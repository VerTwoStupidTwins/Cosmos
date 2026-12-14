# nabu's models, served through llama-swap on port 8080. Measurements: /models/benchmarks/RESULTS.md on nabu.
#
# Clients ask for a role: main on the RX 7900 XT for chats, subagents and long work alike, swapping with
# image when a picture is asked for; helper, which names chats and reads pictures (also called vision), on one P100;
# transcription and speech, Hermes' voice, on the other, with decision, embedding and reranker beside them.
{ config, ... }:
let
  nixos = config.flake.modules.nixos;

  helpers = "/models/helpers";
  imageModels = "/models/image/qwen-image-2.1";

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
      imports = [ nixos.llm-swap ];

      # Hermes on lugh thinks with these models (modules/features/hermes.nix).
      llm.openOnMesh = true;

      # Qwen4 35B-A3B, abliterated: IsValorum's VAL-APEX NanoPlus V3 quant (2026-12-06). It replaced Ornith 1.5 35B-A3B:
      # the first model here to solve all 12 agent tasks (Ornith 10), in ~590 s against ~510, with no malformed tool
      # calls; 18 of 18 tool calls with 5 and with 55 tools, the whole long-session test, and 16 of 16 facts in both
      # compaction runs (Ornith 15 and 13). It reads about 2,070 tokens a second and writes 93-112 with MTP (Ornith
      # 2,300 and 125-170). SC117's GSQ-RCO IQ3_XXS also solved 12, but slower and in 196K.
      # Qwen4 needs llama.cpp b12971 or later (its `qwen4` pre-tokenizer). Its chat template takes reasoning_effort
      # only as off, low, high or xhigh: a number or "medium" fails the request. Hermes sends none, so it thinks at
      # the template's default.
      llm.models.main = {
        backend = "rocm";
        aliases = [ "qwen4-35b" ];
        args =
          let
            dir = "/models/qwen4-35b-nanoplus";
          in
          [
            "-m ${dir}/Qwen4-35B-A3B-VAL-APEX-NanoPlus-V3-Abliterated-00001-of-00002.gguf"
            # Qwen4's per-layer n-gram embeddings (20B parameters) stay in RAM, never on the card: SC117's IQ4_NL
            # table (11.5 GB) read as well and as fast as ISTA's Q8_0 (21.8 GB).
            "--ple ${dir}/Qwen4-35B-A3B-ngram-IQ4_NL.gguf"
            "-ot per_layer_token_embd=CPU"
            "-dev ROCm0"
            "-ngl 99"
            "-fa on"
            # The full native context of the tests, shared by two slots, so a background job needn't wait for a chat.
            # 19.1 GB of the card's 20 after a 21K prompt. (With its vision projector too it took all 20.)
            "-c 262144"
            "-np 2"
            "--kv-unified"
            "-ctk q8_0 -ctv q8_0"
            # Qwen4's MTP layer, shipped as its own file, drafts two tokens at a time (~70% accepted).
            "-md ${dir}/mtp-Qwen4-35B-A3B-Q4_0.gguf"
            "--spec-type draft-mtp"
            "--spec-draft-n-max 2"
            "-ngld 99"
            "-ctkd q8_0 -ctvd q8_0"
            # Its recurrent layers resume a prompt only from a saved state, so other prompts are kept in RAM to resume
            # from rather than reading them again.
            "--cache-ram 32768"
            # The model's own template.
            "--jinja"
            # The model's sampling (from its GGUF), with the presence penalty the Qwen preset pairs it with against
            # endless repetition. Without it, everyday chats at xhigh looped too: on 2026-12-13 a Blender task thought
            # in circles for 11 minutes, on its first step, until Hermes' guard cut it. llama.cpp applies the penalty
            # over the last 64 tokens only, so text quoted from earlier in the context isn't penalised. A request
            # that sends its own value (Hermes' code profile) still wins.
            "--temp 1.0 --top-p 0.95 --top-k 20 --min-p 0 --presence-penalty 1.5"
          ];
        # Pictures take the card while they're drawn (image, below); main's file is in the page cache, so it's back
        # about 4 s after the next request.
        card = "7900xt";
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

      # Qwen-Image 2.1 (Q8, leejet) with Qwen3-VL-8B Q4_K_M as its text encoder (plus its vision part, for editing a
      # reference picture) and its own VAE, on the 7900 XT in main's place. It draws the Foundry art: tokens, item
      # icons and scenes, painterly or anime. Chosen over FLUX.3 Image Klein (2026-11-26, nabu RESULTS.md): 12-14 s a
      # 1024x1024 picture against 19 s, and edits from a reference that keep a character or an item set the same, in
      # 17 s. Peak 19.7 GB of 20 while editing. On a P100, Pascal's fp16 overflowed Klein to blank pictures.
      # LightX2V's 4-step LoRA is applied at runtime and must come with each request, by full path, in the prompt's
      # <sd_cpp_extra_args>{"lora":[…]}</sd_cpp_extra_args>: sd-server ignores LoRA tags in prompts, and merged into a
      # Q8 file a LoRA's delta is lost to rounding. Without it the model wants about 40 steps with CFG.
      llm.models.image = {
        command = lib.concatStringsSep " " [
          (lib.getExe' (pkgs.stable-diffusion-cpp.override {
            rocmSupport = true;
            inherit (config.gpu.amd) rocmPackages;
            rocmGpuTargets = config.gpu.amd.targets;
          }) "sd-server")
          "--listen-port \${PORT}"
          "--diffusion-model ${imageModels}/qwen_image_2.1-Q8_0.gguf"
          "--llm ${imageModels}/Qwen3VL-8B-Instruct-Q4_K_M.gguf"
          "--llm_vision ${imageModels}/mmproj-Qwen3VL-8B-Instruct-F16.gguf"
          "--vae ${imageModels}/vae/qwen_image_2.1_vae_bf16.safetensors"
          "--lora-model-dir ${imageModels}/loras"
          "--lora-apply-mode at_runtime"
          # The 4-step LoRA's settings.
          "--steps 4"
          "--cfg-scale 1"
          "--sampling-method euler"
          "-W 1024 -H 1024"
          # Otherwise every request uses seed 42, and the same prompt always gives the same image.
          "--seed -1"
        ];
        inherit (config.llama.backends.rocm) env units;
        card = "7900xt";
        # Loaded only when a picture is asked for, so main keeps the card the rest of the time.
        preload = false;
        # sd-server answers at once and loads its models with the first request, which takes a few seconds longer.
        checkEndpoint = "/";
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
