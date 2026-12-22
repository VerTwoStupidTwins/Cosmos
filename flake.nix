{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    import-tree.url = "github:vic/import-tree";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Codex for the desktops (modules/features/coding-agents.nix). It keeps its own nixpkgs, so its packages match
    # what numtide's cache holds.
    llm-agents.url = "github:numtide/llm-agents.nix";
    # The homelab's agent (modules/features/hermes.nix). It keeps its own nixpkgs: its patchelf fix only applies to
    # the patchelf in the revision it locks.
    hermes-agent = {
      url = "github:NousResearch/hermes-agent";
      inputs.home-manager.follows = "home-manager";
    };
    llama-cpp = {
      url = "github:ggml-org/llama.cpp";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };
    # Kmic-68's llama.cpp, tuned for two Tesla P100s (sm_60): nabu's CUDA backend builds from it.
    llama-cpp-p100 = {
      url = "github:Kmic-68/llama.cpp/p100-optimizations";
      flake = false;
    };
    # Infrastructure and network diagrams from the NixOS configs (modules/topology.nix).
    nix-topology = {
      url = "github:oddlama/nix-topology";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    stylix = {
      url = "github:nix-community/stylix";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-parts.follows = "flake-parts";
    };
    # Git hooks from the flake: formatting and dead-code checks before each commit (modules/flake-parts.nix).
    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Foundry VTT, packaged per release; the licensed zip is added to the store by hand (modules/features/foundry.nix).
    foundryvtt = {
      url = "github:reckenrode/nix-foundryvtt";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Minecraft servers and loaders, packaged per version (modules/features/minecraft.nix).
    nix-minecraft = {
      url = "github:Infinidoge/nix-minecraft";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Helium, the privacy-focused Chromium browser (modules/desktop/apps.nix); not in nixpkgs.
    helium = {
      url = "github:AlvaroParker/helium-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Jovian-NixOS: SteamOS's gaming mode (Steam Deck UI in gamescope) on NixOS, for macuil, the ROG Ally X.
    jovian = {
      url = "github:Jovian-Experiments/Jovian-NixOS";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Determinate Nix and its daemon, determinate-nixd (modules/base/determinate.nix): Determinate's validated Nix
    # build replaces the nixpkgs one on every host. The determinate flake's own nix input keeps the lock it was built
    # with, so the determinate-nix package comes from Determinate's cache instead of a source build; following our
    # nixpkgs only moves the module's own code, which is cheap.
    determinate = {
      url = "https://flakehub.com/f/DeterminateSystems/determinate/3";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs: inputs.flake-parts.lib.mkFlake { inherit inputs; } (inputs.import-tree ./modules);
}
