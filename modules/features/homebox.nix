# modules/features/homebox.nix
{
  # Homebox, an inventory of the owner's things (D&D minis and dice, hardware, cables), with photos, locations,
  # labels and QR codes, at inventory.gatica.one over NetBird only. Sign-in is Pocket ID's (client "Homebox", cosmos
  # group only, PKCE), sent straight there, with local passwords off; the first sign-in creates the account.
  flake.modules.nixos.homebox =
    { config, ... }:
    let
      port = 7745;
    in
    {
      sops.secrets.homebox-oidc-secret = {
        sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        restartUnits = [ "homebox.service" ];
      };

      services.homebox = {
        enable = true;
        # SQLite, and photos, in /var/lib/homebox (the module's defaults).
        settings = {
          HBOX_WEB_HOST = "127.0.0.1";
          HBOX_WEB_PORT = toString port;
          # Phone photos.
          HBOX_WEB_MAX_UPLOAD_SIZE = "25";
          # A bare hostname: the OIDC code adds the scheme itself (a full URL gave https://https:/…), taking https
          # from nginx's X-Forwarded-Proto, which TRUST_PROXY lets it believe.
          HBOX_OPTIONS_HOSTNAME = "inventory.gatica.one";
          HBOX_OPTIONS_TRUST_PROXY = "true";
          HBOX_OPTIONS_ALLOW_LOCAL_LOGIN = "false";
          HBOX_OIDC_ENABLED = "true";
          HBOX_OIDC_ISSUER_URL = "https://id.gatica.one";
          HBOX_OIDC_CLIENT_ID = "ae69bbbc-e4a3-4e64-9eee-fda3e5db4315";
          HBOX_OIDC_SCOPE = "openid profile email groups";
          HBOX_OIDC_ALLOWED_GROUPS = "cosmos";
          HBOX_OIDC_AUTO_REDIRECT = "true";
          HBOX_OIDC_BUTTON_TEXT = "Sign in with Pocket ID";
        };
        # Read by systemd as a credential and handed to Homebox as an environment variable.
        secrets.HBOX_OIDC_CLIENT_SECRET = config.sops.secrets.homebox-oidc-secret.path;
      };

      systemd.services.homebox = {
        # Pocket ID is on this host too; sign-in needs it answering.
        after = [ "pocket-id.service" ];
        wants = [ "pocket-id.service" ];
      };

      topology.self.services.homebox = {
        name = "Homebox";
        info = "inventory.gatica.one";
        details.role.text = "Home inventory: things, where they are, photos and labels.";
      };

      web.sites.inventory = {
        inherit port;
        healthPath = "/api/v1/status";
        extraConfig = ''
          client_max_body_size 25M;
        '';
        homepage = {
          name = "Homebox";
          group = "Home & auto";
          icon = "homebox.png";
          description = "What's where";
        };
      };

      monitor = {
        units = [ "homebox" ];
        ports.homebox = port;
      };
    };
}
