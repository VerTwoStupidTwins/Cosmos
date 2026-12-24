# modules/features/hermes/dashboard.nix
{
  config,
  lib,
  inputs,
  ...
}:
let
  # The dashboard's address. Phones, the desktop app and browsers reach it only over NetBird (web.nix).
  site = "hermes";
  domain = "gatica.one";
  publicUrl = "https://${site}.${domain}";
  port = config.cosmos.hermesPort;
in
{
  options.cosmos = {
    hermesPort = lib.mkOption {
      type = lib.types.port;
      default = 9119;
    };
    hermesUrl = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = publicUrl;
    };
  };
  config.flake.modules.nixos.hermes = {
    # The dashboard, through nginx with the wildcard certificate. Nothing signs in in front of it: the desktop and
    # phone apps bring their own credentials, and the dashboard asks everyone else to sign in.
    web.sites.${site} = {
      monitoredUnits = [
        "hermes-agent"
        "hermes-backend"
      ];
      inherit port;
      healthPath = "/api/health";
      websockets = true;
      # Desktop attachments arrive in one frame of up to 384 MiB.
      extraConfig = ''
        client_max_body_size 400m;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
      '';
      homepage = {
        name = "Hermes";
        group = "Hermes";
        icon = "mdi-robot-happy-outline";
        description = "The agent: chats, memory, skills, schedules";
      };
    };

    topology.self.services.hermes = {
      name = "Hermes";
      info = "${site}.${domain}";
      details.role.text = "The homelab's agent: desktop, phone and web chats, thinking with nabu's models.";
    };
  };

  # Hermes Desktop on a workstation, connected to lugh's backend.
  config.flake.modules.nixos.hermes-desktop =
    { config, pkgs, ... }:
    {
      sops.secrets.hermes-desktop-token = {
        sopsFile = ../../../secrets/common.yaml;
        owner = "twins";
      };

      environment.systemPackages = [
        # The token is read at launch, because anything passed as extraEnv ends up in the Nix store.
        (inputs.hermes-agent.packages.${pkgs.stdenv.hostPlatform.system}.desktop.override {
          extraEnv.HERMES_DESKTOP_REMOTE_URL = publicUrl;
          extraRun = [
            ''export HERMES_DESKTOP_REMOTE_TOKEN="$(< ${config.sops.secrets.hermes-desktop-token.path})"''
          ];
        })
      ];
    };
}
