# modules/features/hermes/models.nix
# The main agent, delegated work and voice tools share the same model endpoint.

{
  flake.modules.nixos.hermes =
    { hermesPaths, ... }:
    let
      inherit (hermesPaths) designsDir codeProfile cosmosClone;
      # nabu's llama-swap, reached through NetBird's CosmosModels policy. The roles are modules/hosts/nabu/llm.nix's.
      models = "http://nabu.netbird.cloud:8080/v1";
      # llama-swap takes no key, but Hermes' OpenAI-style clients refuse to run without one.
      modelKey = "local";
      onNabu = model: timeout: {
        # With base_url set, Hermes calls that endpoint directly and ignores the provider.
        base_url = models;
        api_key = modelKey;
        inherit model timeout;
      };
      # Keep short auxiliary jobs within their output budgets when they share the reasoning model.
      quickTask =
        role: timeout:
        onNabu role timeout
        // {
          extra_body.chat_template_kwargs.enable_thinking = false;
        };
    in
    {
      services.hermes-agent = {
        environment = {
          # Voice messages go to nabu's Whisper through Hermes' OpenAI-style transcription, which also needs a key.
          STT_OPENAI_BASE_URL = models;
          VOICE_TOOLS_OPENAI_KEY = modelKey;
        };
        settings = {
          # main: Qwen4 35B in Radiance on the 7900 XT (modules/hosts/nabu/llm.nix). A request may reach 262K, but the
          # cache behind all of them holds about one conversation that long, so a conversation compacts at 131K.
          model = {
            provider = "custom";
            base_url = models;
            api_key = modelKey;
            default = "main";
            context_length = 131072;
            supports_vision = true;
          };

          # Main thinks at high. Its Qwen4 template takes only off (Hermes' none), low, high and xhigh, and rejected the
          # medium Hermes sends by default (a 400 on each conversation's first turn, then a retry without it). It was
          # xhigh until 2026-12-14: on the same Blender task (cutting three exact holes in a box) xhigh took 37 minutes
          # and ~567K characters of thinking, compacting its context twice before the first cut, and high took 15
          # minutes and ~152K with the same, exact result (the high run also had the first run's lessons in its skill).
          # A chat can still ask for more with /reasoning xhigh. Set for main only, so the ChatGPT routes keep their own
          # defaults; the code profile sets its own.
          agent.reasoning_overrides.main = "high";
          # A message stops after this many model calls, so a loop can't run on unseen. The longest whole chat up to
          # 2026-12-21 took 199, so real work stays under it. Hermes warns the model at three quarters.
          agent.max_turns = 250;
          agent.budget_warning_ratio = 0.75;

          # Subagents run on main too, so no model swap. Research, UI design and planning go to ChatGPT instead, through
          # Hermes' own provider for the owner's subscription (research-routing). Sign in once per profile, as the
          # hermes user: sudo -u hermes -H hermes auth add openai-codex, then the same with -p code before auth for
          # the code profile. Each prints a code to approve at chatgpt.com.
          # The routes all use gpt-6-sol, which every paid plan has, and differ in how long it thinks.
          delegation = {
            model = "main";
            base_url = models;
            api_key = modelKey;
            backend = "research-routing";
            backends.research-routing = {
              # Everyday research, at medium effort, which uses less of the subscription's allowance.
              model = "gpt-6-sol";
              effort = "medium";
              # Deep dives, only when asked for one.
              deep_model = "gpt-6-sol";
              deep_effort = "xhigh";
              # UI design, with the design skills and the browser to look at its work.
              design_model = "gpt-6-sol";
              design_effort = "high";
              designs_dir = designsDir;
              # Planning a change to Cosmos before it's made. The repo is public, so ChatGPT may read it.
              plan_model = "gpt-6-sol";
              plan_effort = "high";
              # Changes to Cosmos, made by a subagent running as the code profile, in its clone.
              code_profile = codeProfile;
              repo = cosmosClone;
            };
          };

          auxiliary = {
            compression = onNabu "main" 900 // {
              # A large summary spends minutes reading its prompt with no streamed output.
              no_progress_timeout = 600;
            };
            title_generation = quickTask "helper" 120;
            background_review = quickTask "helper" 300;
            curator = quickTask "helper" 600;
            vision = quickTask "vision" 120;
            # The decision model, through its adapter on nabu (approval-adapter.py): Hermes asks over chat, d1-2B answers
            # through /v1/systemone. Asked as "decision", every check got a 501 and fell back to main.
            approval = onNabu "approval" 30;
          };

          stt = {
            provider = "openai";
            language = "en";
            openai.model = "transcription";
          };

          # Spoken replies come from nabu's speech model (Qwen3-TTS, a voice designed for Hermes) rather than Hermes'
          # default, which sends the text to Microsoft. The voice is also speech's default.
          tts = {
            provider = "openai";
            openai = {
              base_url = models;
              model = "speech";
              voice = "female-b";
            };
          };
          # Hermes Desktop would otherwise call the speech servers itself.
          voice.client_direct = false;
        };
      };
    };

}
