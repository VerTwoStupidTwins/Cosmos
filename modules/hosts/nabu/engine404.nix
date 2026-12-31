# modules/hosts/nabu/engine404.nix
# The P100 pair serves text and tools while Radiance handles images.
{
  hosts.nabu =
    { config, pkgs, ... }:
    let
      cuda = config.gpu.nvidia.cudaPackages;
      # Junk GPU Lab's Pascal kernels and matched Q4E profile.
      src = pkgs.fetchzip {
        url = "https://codeload.github.com/junkgpulab/404-engine/tar.gz/0f4721a56e7d3a05fc090ef14c176bc1713f2acb";
        extension = "tar.gz";
        hash = "sha256-adZ7XOtH5G++O1VF0hE7hh8fFpnOaBrwSB6JchCNe0s=";
      };
      engine = pkgs.gcc14Stdenv.mkDerivation {
        pname = "engine404";
        version = "0f4721a";
        inherit src;
        nativeBuildInputs = [
          cuda.cuda_nvcc
          cuda.cuda_cuobjdump
          cuda.cuda_nvdisasm
          # Upstream checks for these even when building just the CUDA executable.
          pkgs.cmake
          pkgs.gitMinimal
          pkgs.python3
        ];
        buildInputs = [
          cuda.cuda_cudart
          cuda.cccl
        ];
        dontConfigure = true;
        buildPhase = ''
          export HOSTCXX="$CXX" HOME="$TMPDIR"
          # The optimizer replays nvcc's dry run as shell commands. The compiler-bindir
          # line is metadata with an invalid shell variable name.
          sed -i '/^  awk -v fix/i\  sed -i "/^compiler-bindir=/d" "$K/steps.sh"' engine-q4e/build.sh
          bash engine-q4e/build.sh
        '';
        installPhase = ''
          install -Dm755 engine-q4e/build/q4e "$out/bin/q4e"
        '';
      };
      # The Qwen4 template patch in 404's setup.sh targets Strata v0.2.9.
      strataSrc = pkgs.fetchzip {
        url = "https://codeload.github.com/Niko1221/Strata/tar.gz/c62d5e3a15b40ea51c96aae9e8d36928965f53ab";
        extension = "tar.gz";
        hash = "sha256-eFuyhZQQNoskUXGB/RkaPvBslg16PZjCS3c8xyl4oZk=";
      };
      python = pkgs.python3.withPackages (p: [
        p.jinja2
        p.numpy
        p.pillow
        p.psutil
        p.pyyaml
        p.regex
        p.requests
        p.tqdm
      ]);
      strata = pkgs.runCommand "strata-404" { } ''
        cp -r ${strataSrc} "$out"
        chmod -R u+w "$out"
        ${python}/bin/python ${src}/engine-q35/serve_qwen4.py "$out"
        patch -d "$out" -p1 < ${./engine404/boolean.patch}
        PYTHONPATH="$out/serve" ${python}/bin/python ${./engine404/test_tools.py}
        ${python}/bin/python "$out/serve/server.py" --help >/dev/null
      '';
      models = "/models/404/models";
      port = "8093";
      units = config.llama.backends.cuda.units;
    in
    {
      system.build.engine404 = engine;
      system.build.strata404 = strata;
      # Retired image weights under home are still reproducible and too large for nightly backups.
      backup.exclude = [ "/home/*/p100-test/models" ];

      # Direct model names bypass the image router for text-only clients.
      llm.peers.engine404 = {
        proxy = "http://127.0.0.1:${port}";
        models = [
          "engine404"
          "qwen4-35b"
        ];
        timeouts.responseHeader = 600;
      };
      systemd.services.engine404 = {
        description = "404 Engine on both Tesla P100s";
        wantedBy = [ "multi-user.target" ];
        after = units;
        wants = units;
        path = [
          python
          pkgs.jq
          config.gpu.nvidia.driver.bin
        ];
        environment = {
          CUDA_DEVICE_ORDER = "PCI_BUS_ID";
          HOME = "/run/engine404";
          LD_LIBRARY_PATH = "/run/opengl-driver/lib";
        };
        serviceConfig = {
          DynamicUser = true;
          SupplementaryGroups = [
            "video"
            "render"
            "models"
          ];
          RuntimeDirectory = "engine404";
          RuntimeDirectoryMode = "0700";
          WorkingDirectory = "/run/engine404";
          LimitMEMLOCK = "infinity";
          Restart = "on-failure";
          RestartSec = 30;
        };
        script = ''
          python ${strata}/tools/strata_tokenizer.py \
            --gguf ${models}/Qwen4-35B-A3B-abliterated-UD-Q4_K_XL-00001-of-00002.gguf --out .
          python ${src}/profile/fill_profile.py --models ${models} --mtp nextn \
            --tokenizer "$PWD/tokenizer" --logs "$PWD" --model qwen4_35b --gpu 0,1 \
            --exe ${engine}/bin/q4e --engine q4e --quant abliterated --out profile.json
          python ${src}/profile404.py . --chats
          # A 512K primary caused heavy zram use on startup with Mistral resident.
          jq -e '
            .model_name = "main" |
            .aliases = ["engine404", "qwen4-35b"] |
            (.args | index("--max-context") // error("missing context flag")) as $i |
            .args[$i+1] = "262144" |
            .env.Q4E_SLOT_CTX = "131072,65536,65536" |
            .env.Q4E_SLOT_TIER = "host"
          ' profile-404-chats.json > server.json
          exec python ${strata}/serve/server.py --engine strata --config "$PWD/server.json" \
            --host 127.0.0.1 --port ${port}
        '';
      };
    };
}
