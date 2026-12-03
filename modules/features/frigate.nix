# modules/features/frigate.nix
#
# Frigate on kuebiko: records the cameras and detects what passes. Object detection runs on the RTX A2000 (ONNX Runtime
# on CUDA, with a YOLOv9 model) and video decoding on it too (NVDEC). Frigate keeps its config, database and model
# cache on the SSD; recordings, clips and exports live on the IronWolf, each its own bcachefs subvolume
# (hosts/kuebiko/disko.nix). lugh serves it as frigate.gatica.one, behind Pocket ID, to the owner's devices only.
#
# The model isn't in the repo (it's a 30 MB export): it lives at ${model} on kuebiko, made once with the export in
# Frigate's docs (YOLOv9, size s, 320×320; modules/hosts/kuebiko/README.md has the steps).
#
# Cameras go in services.frigate.settings.cameras, their RTSP passwords in secrets/kuebiko.yaml.
{ config, ... }:
let
  kuebiko = config.cosmos.netbird.peers.kuebiko.ip;
  hostname = "frigate.gatica.one";
  model = "/var/lib/frigate/models/yolov9-s-320.onnx";
  # Its media, each a subvolume on the IronWolf (hosts/kuebiko/disko.nix).
  media = map (name: "/var/lib/frigate/${name}") [
    "recordings"
    "clips"
    "exports"
  ];
in
{
  flake.modules.nixos.frigate =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      # Frigate with ONNX Runtime built for CUDA, for the A2000 (only its capability, from gpu-nvidia). TensorRT and
      # NCCL stay off: one card, and TensorRT isn't downloadable without an NVIDIA account. Its Python wheel is built
      # for Frigate's Python, not nixpkgs' default one.
      python3Packages = pkgs.python313Packages;
      onnxruntime = pkgs.onnxruntime.override {
        inherit python3Packages;
        cudaSupport = true;
        cudaPackages = config.gpu.nvidia.cudaPackages;
        tensorrtSupport = false;
        ncclSupport = false;
      };
      # YOLO's 80 COCO classes, in its order. Frigate's docs point at /labelmap/coco-80.txt, which only its container
      # image has.
      labelmap = pkgs.writeText "coco-80.txt" (
        lib.concatLines [
          "person"
          "bicycle"
          "car"
          "motorcycle"
          "airplane"
          "bus"
          "train"
          "truck"
          "boat"
          "traffic light"
          "fire hydrant"
          "stop sign"
          "parking meter"
          "bench"
          "bird"
          "cat"
          "dog"
          "horse"
          "sheep"
          "cow"
          "elephant"
          "bear"
          "zebra"
          "giraffe"
          "backpack"
          "umbrella"
          "handbag"
          "tie"
          "suitcase"
          "frisbee"
          "skis"
          "snowboard"
          "sports ball"
          "kite"
          "baseball bat"
          "baseball glove"
          "skateboard"
          "surfboard"
          "tennis racket"
          "bottle"
          "wine glass"
          "cup"
          "fork"
          "knife"
          "spoon"
          "bowl"
          "banana"
          "apple"
          "sandwich"
          "orange"
          "broccoli"
          "carrot"
          "hot dog"
          "pizza"
          "donut"
          "cake"
          "chair"
          "couch"
          "potted plant"
          "bed"
          "dining table"
          "toilet"
          "tv"
          "laptop"
          "mouse"
          "remote"
          "keyboard"
          "cell phone"
          "microwave"
          "oven"
          "toaster"
          "sink"
          "refrigerator"
          "book"
          "clock"
          "vase"
          "scissors"
          "teddy bear"
          "hair drier"
          "toothbrush"
        ]
      );
      frigate = pkgs.frigate.override {
        python313Packages = python3Packages.overrideScope (
          _: super: { onnxruntime = super.onnxruntime.override { inherit onnxruntime; }; }
        );
      };
    in
    {
      services.frigate = {
        enable = true;
        package = frigate;
        inherit hostname;
        settings = {
          # Decoding on the A2000; the full ffmpeg build has CUDA's hardware decoding (the default headless one
          # hasn't).
          ffmpeg = {
            path = pkgs.ffmpeg-full;
            hwaccel_args = "preset-nvidia";
          };

          detectors.a2000 = {
            type = "onnx";
            device = "0";
          };
          model = {
            model_type = "yolo-generic";
            path = model;
            labelmap_path = "${labelmap}";
            width = 320;
            height = 320;
            input_tensor = "nchw";
            input_dtype = "float";
          };

          # Kept on the IronWolf: continuous recordings a week, anything with a detection in it a month.
          record = {
            enabled = true;
            continuous.days = 7;
            alerts.retain.days = 30;
            detections.retain.days = 30;
          };
          snapshots = {
            enabled = true;
            retain.default = 30;
          };

          # No login of its own: Pocket ID on lugh is the sign-in. Otherwise it's two logins, and lugh's health check
          # gets a 401. This nginx is reachable over NetBird only: from lugh (policy CosmosNvrProxy) and the owner's
          # admin devices (CosmosAdminAccess), all of them the owner's.
          auth.enabled = false;
          # With its login off, Frigate takes the role from the proxy's headers and falls back to this; lugh sends
          # none, and the stock fallback, viewer, can't add cameras or change settings.
          proxy.default_role = "admin";

          # None yet: each camera goes here, its password from sops.
          cameras = { };
        };
      };

      # Frigate's processes reach the card through the driver's libraries (onnxruntime, ffmpeg's CUDA decoding).
      systemd.services.frigate = {
        environment.LD_LIBRARY_PATH = "/run/opengl-driver/lib";
        # The recordings drive mounts with nofail: without it Frigate would record onto the SSD, so it waits.
        unitConfig.RequiresMountsFor = media;
        serviceConfig.SupplementaryGroups = [ "video" ];
        # The media subvolumes' roots belong to root when they're made (and on a replacement drive); Frigate's they
        # must be, or it can't write into them. Run as root ("+"), before the module's own steps.
        serviceConfig.ExecStartPre = lib.mkBefore [
          "+${lib.getExe' pkgs.coreutils "chown"} frigate:frigate ${lib.concatStringsSep " " media}"
        ];
      };

      # Frigate's nginx, for lugh's proxy only: port 80 on NetBird, which lets only lugh in (policy CosmosNvrProxy).
      networking.firewall.interfaces."nb-wt0".allowedTCPPorts = [ 80 ];

      monitor.units = [ "frigate" ];

      topology.self.services.frigate = {
        name = "Frigate";
        info = "Camera recorder, detection on the A2000";
        details.site.text = hostname;
      };
    };

  # lugh's side: frigate.gatica.one, proxied to kuebiko's nginx over NetBird. Private (the owner's devices), behind
  # Pocket ID, since Frigate's own API port has no sign-in.
  flake.modules.nixos.frigate-site = {
    web.sites.frigate = {
      upstream = "http://${kuebiko}:80";
      shared = false;
      sso = true;
      healthPath = "/api/version";
      # Live view and events over WebSockets; video streams pass through as they come.
      websockets = true;
      extraConfig = ''
        proxy_buffering off;
      '';
      homepage = {
        name = "Frigate";
        group = "Apps";
        icon = "frigate.png";
        description = "Cameras and what they've seen";
      };
    };
  };
}
