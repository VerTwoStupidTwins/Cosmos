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
        # Beside SYCL, to compare: the Qwen 3.5-family models' recurrent layers are newer than most SYCL kernels.
        nixos.llama-vulkan
      ];

      # Placeholder until the B580's coding model is chosen (agent test on the card): Defiant Fable 9B, nabu's helper,
      # whose settings are known.
      llm.models.coder = {
        backend = "sycl";
        args = [
          "-m ${config.llama.modelsDir}/defiant-fable-9b/Qwen3.5-9B-The-Defiant-Fable-Uncnr-Heretic-plusIQ-TOOLS-NEO-MAX-MTP-Q6_K.gguf"
          # The B580, lugh's only GPU.
          "-dev SYCL0"
          "-ngl 99"
          # Two slots sharing the context, so two coding subagents can work at once.
          "-c 96000"
          "-np 2"
          "--kv-unified"
          "--spec-type draft-mtp"
          "--spec-draft-n-max 2"
          "--jinja"
          "--temp 0.6 --top-p 0.95 --top-k 20"
        ];
      };

      wolf.pauseWhileStreaming = [ "llama-swap.service" ];
    };
}
