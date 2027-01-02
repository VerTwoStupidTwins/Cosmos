# modules/features/networking/identity.nix
{
  # The homelab's sign-in: Pocket ID at id.gatica.one, passkeys only (no passwords to phish), as the OIDC provider for
  # the sites (Grafana itself, the rest through oauth2-proxy). A private site, so only the owner's devices reach it.
  # Its OIDC clients and groups are made through its API with the static API key (pocket-id-env), from lugh; the
  # owner's passkey is registered once at id.gatica.one/setup. Losing its database means registering passkeys again.
  flake.modules.nixos.identity =
    { config, lib, ... }:
    let
      port = 1411;
      authPort = 4180;
    in
    {
      # ENCRYPTION_KEY (its signing keys at rest) and STATIC_API_KEY (admin API access, for setting up clients).
      sops.secrets.pocket-id-env.sopsFile = ../../../secrets/${config.networking.hostName}.yaml;

      services.pocket-id = {
        enable = true;
        environmentFile = config.sops.secrets.pocket-id-env.path;
        settings = {
          APP_URL = "https://id.gatica.one";
          HOST = "127.0.0.1";
          PORT = port;
          TRUST_PROXY = true;
          ANALYTICS_DISABLED = true;
          VERSION_CHECK_DISABLED = true;
          # There's no mail to verify addresses with, and every account is made by the owner (no sign-ups), so its
          # email is the owner's word. oauth2-proxy refuses an unverified one.
          EMAILS_VERIFIED = true;
        };
      };

      # For the homelab map (modules/topology.nix).
      topology.self.services.pocket-id = {
        name = "Pocket ID";
        info = "id.gatica.one";
        details.role.text = "Passkey sign-in (OIDC) for the homelab's sites.";
      };

      web.sites.id = {
        monitoredUnits = [ "pocket-id" ];
        listener = "pocket-id";
        inherit port;
        healthPath = "/healthz";
        homepage = {
          name = "Pocket ID";
          group = "Infrastructure";
          icon = "pocket-id.png";
          description = "Passkeys and sign-in";
        };
      };

      # The external NetBird proxy terminates TLS under gatica.one. A domain cookie
      # would reach it before our gateway could remove the header. Each private
      # site must start and finish its own login to receive a host-only cookie.
      sops.secrets.oauth2-proxy-env.sopsFile = ../../../secrets/${config.networking.hostName}.yaml;

      services.oauth2-proxy = {
        enable = true;
        provider = "oidc";
        oidcIssuerUrl = "https://id.gatica.one";
        clientID = "3122d664-0072-45ee-8f22-579c32435d53";
        # OAUTH2_PROXY_CLIENT_SECRET and OAUTH2_PROXY_COOKIE_SECRET.
        keyFile = config.sops.secrets.oauth2-proxy-env.path;
        redirectURL = "/oauth2/callback";
        scope = "openid email profile groups";
        httpAddress = "http://127.0.0.1:${toString authPort}";
        # nginx only asks; it never proxies the site itself through oauth2-proxy.
        upstream = [ "static://202" ];
        reverseProxy = true;
        trustedProxyIP = [ "127.0.0.1" ];
        setXauthrequest = true;
        email.domains = [ "*" ];
        cookie = {
          name = "__Host-cosmos";
          secure = true;
          expire = "168h";
          refresh = "1h";
        };
        extraConfig = {
          code-challenge-method = "S256";
          skip-provider-button = true;
        };
        nginx.domain = "auth.gatica.one";
      };

      # Keep the module's group checks and refresh handling. Only the login
      # redirect and callback routes need to live on each protected hostname.
      services.nginx.virtualHosts = lib.mapAttrs (host: _: {
        locations = {
          "@redirectToAuth2ProxyLogin".return =
            lib.mkForce "302 https://${host}/oauth2/start?rd=$request_uri";
          "/oauth2/" = {
            proxyPass = config.services.oauth2-proxy.httpAddress;
            extraConfig = ''
              auth_request off;
              proxy_set_header X-Scheme $scheme;
              proxy_set_header X-Auth-Request-Redirect $request_uri;
            '';
          };
        };
      }) config.services.oauth2-proxy.nginx.virtualHosts;

      web.sites.auth = {
        monitoredUnits = [ "oauth2-proxy" ];
        listener = "oauth2-proxy";
        port = authPort;
        healthPath = "/ping";
      };
    };
}
