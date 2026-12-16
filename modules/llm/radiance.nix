# modules/llm/radiance.nix
#
# Radiance (codeberg.org/StillDeadcode/radiance, Apache-2.0): an inference server for AMD cards with its own kernels
# for each card family (RDNA2-4, Vega 20, CDNA1), serving models from its .rad containers, with continuous batching,
# a prefix cache and speculative drafting. A host lists the models under radiance.settings.models in Radiance's own
# YAML terms (docs/GUIDE.md in its repo); llama-swap passes the clients' requests for them on as a peer (llm.peers),
# so clients keep asking for roles such as main.
#
# It runs from the published image, pinned by digest, because that image is the build that was measured on nabu
# (2026-12-15, /models/benchmarks/RESULTS.md). The image has kernels for gfx11 and gfx12 cards only: an MI50 (gfx906)
# needs Radiance built from source, which is the step to take when one arrives.
{ config, ... }:
let
  nixos = config.flake.modules.nixos;
in
{
  flake.modules.nixos.radiance =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.radiance;
      configFile = (pkgs.formats.yaml { }).generate "radiance.yaml" (
        lib.recursiveUpdate {
          server = {
            host = "127.0.0.1";
            inherit (cfg) port;
          };
        } cfg.settings
      );
    in
    {
      imports = [ nixos.gpu-amd ];

      options.radiance = {
        enable = lib.mkEnableOption "Radiance";

        image = lib.mkOption {
          type = lib.types.str;
          # 2.9.0 (`latest` on 2026-12-15, built 2026-12-10). A new release is taken by changing the digest.
          default = "docker.io/stilldeadcode/radiance@sha256:cd312e7a25a0b4f2d1e7a56c3a456d9eab5ba96baf088077af081227213c58ca";
          description = "The Radiance image, by digest.";
        };

        port = lib.mkOption {
          type = lib.types.port;
          default = 8092;
          description = "Where Radiance serves, on localhost only: clients reach it through llama-swap.";
        };

        modelsDir = lib.mkOption {
          type = lib.types.str;
          default = "/models";
          description = "The folder with the .rad containers, given to Radiance read-only at the same path.";
        };

        settings = lib.mkOption {
          type = (pkgs.formats.yaml { }).type;
          default = { };
          description = "Radiance's configuration (models, memory, ...); the server's address and port are set here.";
        };
      };

      config = lib.mkIf cfg.enable {
        virtualisation.podman.enable = true;
        virtualisation.oci-containers.backend = "podman";

        virtualisation.oci-containers.containers.radiance = {
          inherit (cfg) image;
          cmd = [
            "--config"
            "/etc/radiance/radiance.yaml"
          ];
          volumes = [
            "${configFile}:/etc/radiance/radiance.yaml:ro"
            "${cfg.modelsDir}:${cfg.modelsDir}:ro"
          ];
          # As Radiance's own compose files run it (deploy/compose/tp1.yaml): host networking, the cards' devices,
          # unlimited locked memory and no seccomp filter. It pins its host-side weights (on nabu ~19 GiB of n-gram
          # table and an 8 GiB pool for experts that miss the card) and locks them against swap, which the default
          # 8 MiB memlock limit refuses (it still serves, but those pages can be swapped out). Docker's default
          # seccomp profile refuses io_uring (its reads from the model file) and the NUMA calls the ROCm runtime
          # makes; Podman's is the same.
          extraOptions = [
            "--network=host"
            "--device=/dev/kfd"
            "--device=/dev/dri"
            "--ulimit=memlock=-1:-1"
            "--security-opt=seccomp=unconfined"
            # Passes the stop signal on, so it finishes its requests and frees the card before it exits.
            "--init"
          ];
        };

        # The cards' power limits are set before it takes them (they apply to a running card, but this keeps the
        # order llama.cpp's ROCm models had). oci-containers gives it 120 s to drain its requests when it stops.
        systemd.services.podman-radiance =
          let
            units = lib.optional (config.gpu.amd.powerLimits != { }) "gpu-power-limits-amd.service";
          in
          {
            after = units;
            wants = units;
          };

        # The homelab plate shows it among the host's services (modules/features/monitor.nix).
        monitor.units = [ "podman-radiance" ];

        topology.self.services.radiance = {
          name = "Radiance";
          info = "Models on the AMD cards, on localhost:${toString cfg.port} behind llama-swap";
          details = lib.mapAttrs (_: model: { text = model.model or ""; }) (cfg.settings.models or { });
        };
      };
    };
}
