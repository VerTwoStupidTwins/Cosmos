# lugh's model, served through llama-swap on port 8080: a coding model on the Arc B580, for Hermes' coding subagents.
# The card is the games' too: while Wolf streams, llama-swap is stopped (wolf.pauseWhileStreaming), and Hermes falls
# back to nabu's main. Measurements: /models/benchmarks/RESULTS.md on nabu.
{ config, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  hosts.lugh =
    { config, ... }:
    {
      imports = [
        nixos.llm-swap
        nixos.llama-sycl
        # Beside SYCL, to compare: SYCL read prompts 1.5-1.7x and wrote 1.2-1.3x faster than Vulkan on the B580.
        nixos.llama-vulkan
      ];

      # Ornith 1.5 9B (Qwen 3.5 family, trained for agentic coding), chosen in the agent test on the card (2026-12-06):
      # 10 of 12 tasks against 9 for Mellum 2.1 and Defiant Fable, at half Mellum's time, every tool call clean. Writes
      # about 117 tokens a second with its DFlash draft, and reads a 52,000-token prompt at about 630 a second.
      llm.models.coder =
        let
          dir = "${config.llama.modelsDir}/ornith-1.5-9b";
        in
        {
          backend = "sycl";
          args = [
            "-m ${dir}/Ornith-1.5-9B-Q6_K.gguf"
            # The B580, lugh's only GPU.
            "-dev SYCL0"
            "-ngl 99"
            # Two slots sharing the context, so two coding subagents can work at once. With a 16-bit cache it's 400 MB
            # past the card's 12 GB; the 8-bit cache needs flash attention.
            "-c 96000"
            "-np 2"
            "--kv-unified"
            "-fa on"
            "-ctk q8_0 -ctv q8_0"
            # Its block-diffusion draft (ornith-ai/Ornith-1.5-9B-DFlash, as GGUF from abenzerps): about two in three
            # drafted tokens are kept.
            "--spec-type draft-dflash"
            "-md ${dir}/Ornith-1.5-9B-DFlash-Q8_0.gguf"
            "-ngld 99"
            "-ctkd q8_0 -ctvd q8_0"
            "--jinja"
            # The sampling Ornith's own coding benchmarks used.
            "--temp 1.0 --top-p 0.95"
          ];
        };

      wolf.pauseWhileStreaming = [ "llama-swap.service" ];
    };
}
