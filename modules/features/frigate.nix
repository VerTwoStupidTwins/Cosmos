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
# Each camera is a pair of go2rtc streams (main and sub) and a Frigate camera reading them from go2rtc, so the camera
# has one connection and live view plays smoothly (go2rtc's MSE, through Frigate's nginx). Passwords live in
# secrets/kuebiko.yaml (frigate-cameras-env, URL-encoded), which go2rtc reads as environment variables.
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
      # A Frigate camera on go2rtc's streams <name> (recorded, with its audio) and <name>_sub (detection).
      camera =
        name: extra:
        lib.recursiveUpdate {
          ffmpeg = {
            output_args.record = "preset-record-generic-audio-aac";
            inputs = [
              {
                path = "rtsp://127.0.0.1:8554/${name}";
                input_args = "preset-rtsp-restream";
                roles = [ "record" ];
              }
              {
                path = "rtsp://127.0.0.1:8554/${name}_sub";
                input_args = "preset-rtsp-restream";
                roles = [ "detect" ];
              }
            ];
          };
          detect = {
            enabled = true; # off unless set
            width = 704;
            height = 480;
            fps = 5;
          };
          live.streams = {
            Main = name;
            Sub = "${name}_sub";
          };
        } extra;
      # An Amcrest (Dahua) camera's main and sub streams, for go2rtc.
      amcrest = ip: password: {
        main = "rtsp://admin:${password}@${ip}:554/cam/realmonitor?channel=1&subtype=0";
        sub = "rtsp://admin:${password}@${ip}:554/cam/realmonitor?channel=1&subtype=1";
      };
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

          # The streams as go2rtc has them (below), so Frigate knows live view's names; the password stays a placeholder.
          go2rtc.streams = config.services.go2rtc.settings.streams;

          cameras = {
            # By the front door, under the eave, looking down the driveway to the street. Amcrest, 2960×1668 main
            # and 704×480 sub stream, both H.264 at 20 fps with AAC audio.
            porch = camera "porch" {
              # Drawn in Frigate's mask editor: the concrete from the garage out to the sidewalk, and the walkway by
              # the door; not the street or the neighbours'.
              zones.driveway.coordinates = "0.109,0.54,0.341,0.347,0.55,0.312,0.976,0.577,0.99,0.659,0.727,0.997,0.141,1";
              # The camera's clock, top right, whose seconds would count as motion.
              motion.mask.clock = {
                friendly_name = "Camera clock";
                coordinates = "0.65,0,1,0,1,0.11,0.65,0.11";
              };
              # Review only what happens in the driveway: passing cars and walkers on the street stay out of it.
              review = {
                alerts.required_zones = [ "driveway" ];
                detections.required_zones = [ "driveway" ];
              };
            };
          };

          # Driveway things: people, vehicles and animals. Parked cars count once, as stationary objects.
          objects.track = [
            "person"
            "car"
            "bicycle"
            "motorcycle"
            "dog"
            "cat"
          ];
          # Alerts (kept, and worth a notification) are people; vehicles and animals are detections, the quieter list.
          review.alerts.labels = [ "person" ];
        };
      };

      # go2rtc: the cameras' one connection each, restreamed to Frigate and live view. Only on this machine; Frigate's
      # nginx (the module's frigate-go2rtc upstream) serves live view from it. ${AMCREST_PASSWORD} comes from sops.
      services.go2rtc = {
        enable = true;
        settings = {
          api.listen = "127.0.0.1:1984";
          rtsp.listen = "127.0.0.1:8554";
          streams =
            let
              porch = amcrest "10.77.10.40" "\${AMCREST_PASSWORD}";
            in
            {
              porch = porch.main;
              porch_sub = porch.sub;
            };
        };
      };
      sops.secrets.frigate-cameras-env.sopsFile = ../../secrets/kuebiko.yaml;
      systemd.services.go2rtc.serviceConfig.EnvironmentFile =
        config.sops.secrets.frigate-cameras-env.path;
      systemd.services.frigate.wants = [ "go2rtc.service" ];

      # Frigate's Logs page reads its Docker image's s6 logs (/dev/shm/logs/<service>/current, "<time>  <message>"
      # lines); here the logs are in journald. This copies them to /run/frigate-logs, which Frigate sees as /dev/shm/logs
      # (its /dev/shm is a private tmpfs). It restarts daily, starting the files over (they're in RAM) from the last
      # thousand lines.
      systemd.services.frigate-logs = {
        description = "Frigate's logs as files for its Logs page";
        before = [ "frigate.service" ];
        wantedBy = [ "frigate.service" ];
        script =
          lib.concatMapStrings
            (unit: ''
              mkdir -p /run/frigate-logs/${unit}
              journalctl -f -n 1000 -o short-iso-precise -u ${unit}.service \
                | sed -u -E 's/^(\S+) \S+ [^:]+: /\1  /' > /run/frigate-logs/${unit}/current &
            '')
            [
              "frigate"
              "go2rtc"
              "nginx"
            ]
          + "wait\n";
        path = [
          pkgs.systemd
          pkgs.gnused
        ];
        serviceConfig = {
          Restart = "always";
          RuntimeMaxSec = "1d";
        };
      };
      systemd.tmpfiles.rules = [ "d /run/frigate-logs 0755 root root -" ];

      # Frigate's processes reach the card through the driver's libraries (onnxruntime, ffmpeg's CUDA decoding).
      systemd.services.frigate = {
        environment.LD_LIBRARY_PATH = "/run/opengl-driver/lib";
        # The recordings drive mounts with nofail: without it Frigate would record onto the SSD, so it waits.
        unitConfig.RequiresMountsFor = media;
        serviceConfig.SupplementaryGroups = [ "video" ];
        serviceConfig.BindReadOnlyPaths = [ "/run/frigate-logs:/dev/shm/logs" ];
        # The media subvolumes' roots belong to root when they're made (and on a replacement drive); Frigate's they
        # must be, or it can't write into them. Run as root ("+"), before the module's own steps.
        serviceConfig.ExecStartPre = lib.mkBefore [
          "+${lib.getExe' pkgs.coreutils "chown"} frigate:frigate ${lib.concatStringsSep " " media}"
        ];
      };

      # Frigate's nginx, for lugh's proxy only: port 80 on NetBird, which lets only lugh in (policy CosmosNvrProxy).
      networking.firewall.interfaces."nb-wt0".allowedTCPPorts = [ 80 ];

      monitor.units = [
        "frigate"
        "go2rtc"
      ];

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
        group = "Home & auto";
        icon = "frigate.png";
        description = "Cameras and what they've seen";
        # Cameras, uptime and the latest events, from the same nginx lugh proxies (its API has no sign-in).
        widget = {
          type = "frigate";
          url = "http://${kuebiko}:80";
          enableRecentEvents = true;
        };
      };
    };
  };
}
