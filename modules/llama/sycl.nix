# modules/llama/sycl.nix
#
# llama.cpp on Intel Arc cards through SYCL, which runs on Level Zero from Intel's compute runtime. On lugh, Vulkan
# slowed sharply on the Arc cards with long prompts: 40,000 tokens into a chat, the helper read 248 tokens a second
# and wrote 23, against 1,471 and 45 with SYCL.
{ config, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  flake.modules.nixos.llama-sycl =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      runtime = config.gpu.intel.computeRuntime;
    in
    {
      imports = [
        nixos.llama
        nixos.gpu-intel
      ];

      llama.backends.sycl = {
        # The llama.cpp flake has no SYCL build, so this is nixpkgs' package on the same source, without the web UI
        # and without the tests, which need PyTorch.
        package = (pkgs.llama-cpp.override { syclSupport = true; }).overrideAttrs (old: {
          inherit (config.llama) src version;
          doCheck = false;
          nativeBuildInputs = builtins.filter (
            p: !(lib.hasPrefix "nodejs" (p.pname or p.name or "")) && (p.name or "") != "npm-config-hook"
          ) old.nativeBuildInputs;
          npmDeps = null;
          preConfigure = "";
          cmakeFlags = old.cmakeFlags ++ [
            "-DLLAMA_BUILD_WEBUI=OFF"
            # Half-precision maths in the SYCL kernels, as on lugh.
            "-DGGML_SYCL_F16=ON"
          ];
        });

        env = {
          # SYCL finds Intel's driver through these rather than through /run/opengl-driver.
          LD_LIBRARY_PATH = "${runtime}/lib";
          OCL_ICD_VENDORS = "${runtime}/etc/OpenCL/vendors";
          # The driver compiles SYCL's kernels for the card the first time they run: on lugh's B580 a model took 87 s
          # to load and its first request wrote 2 tokens a second. Compiled kernels are kept in llama-swap's cache
          # directory (anyone else running these programs can't write there, and compiles each time), so it's paid
          # once, not at every start (and lugh's llama-swap starts again after every game stream).
          NEO_CACHE_PERSISTENT = "1";
          NEO_CACHE_DIR = "/var/cache/llama-swap";
        };

        devicePrefix = "SYCL";
        units = lib.optional (config.gpu.intel.powerLimits != { }) "gpu-power-limits-intel.service";
      };
    };
}
