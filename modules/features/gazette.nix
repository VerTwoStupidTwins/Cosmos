# modules/features/gazette.nix
{
  # The Cosmos Gazette at gazette.gatica.one (NetBird only): the homelab's news cried by a fantasy town crier. Every
  # morning a paper on yesterday (Prometheus's numbers, the day's AI news from a Tavily search with the crier's
  # commentary, and the best unread items in Miniflux), on the 1st an
  # illustrated review of last month, on 1 January an illustrated Cosmos Wrapped of the year. nabu's main model writes
  # it and its image model draws the covers (gazette/gazette.py). The editions are static files nginx serves, with an
  # Atom feed that Miniflux subscribes to on its own, in a Gazette category.
  #
  # By hand, as root: `systemctl start gazette@daily-2026-11-28`, `gazette@monthly-2026-11`, `gazette@wrapped-2026`
  # (an early Wrapped counts this month so far), or `gazette@publish` to rebuild the pages. Wrapped is built from the
  # monthly numbers kept in /var/lib/gazette/stats, since Prometheus keeps only 90 days: a month without a review can
  # be backfilled while Prometheus still has it.
  #
  # Miniflux's API key (made in its settings → API Keys) is the sops secret gazette-miniflux-token; without it the
  # paper still goes out, without news, and Miniflux has to be subscribed by hand.
  flake.modules.nixos.gazette =
    {
      config,
      pkgs,
      ...
    }:
    let
      port = 8097;
      state = "/var/lib/gazette";
      local = "http://127.0.0.1:${toString port}";
      gazette = pkgs.writeShellScript "gazette" ''exec ${pkgs.python3.interpreter} ${./gazette/gazette.py} "$@"'';
    in
    {
      sops.secrets.gazette-miniflux-token = {
        sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        owner = "gazette";
      };
      # The same web search key Hermes uses (hermes.nix), for the AI Dispatch.
      sops.secrets.tavily-api-key.sopsFile = ../../secrets/common.yaml;

      users.users.gazette = {
        isSystemUser = true;
        group = "gazette";
        home = state;
      };
      users.groups.gazette = { };

      systemd.services."gazette@" = {
        description = "The Cosmos Gazette: %i";
        after = [
          "network-online.target"
          "prometheus.service"
          "miniflux.service"
        ];
        wants = [ "network-online.target" ];
        environment = {
          STATE = state;
          PROMETHEUS = "http://127.0.0.1:${toString config.services.prometheus.port}";
          MINIFLUX = "http://${config.services.miniflux.config.LISTEN_ADDR}";
          MODELS = "http://nabu.netbird.cloud:8080/v1";
          # Qwen-Image's 4-step LoRA on nabu (modules/hosts/nabu/llm.nix), as Hermes' art tool sends it.
          IMAGE_LORA = "/models/image/qwen-image-2.1/loras/lightx2v-4step.safetensors:1";
          SITE = "https://gazette.gatica.one";
          # Miniflux reads the feed here, from nginx's local side.
          FEED_FOR_MINIFLUX = "${local}/feed.xml";
        };
        serviceConfig = {
          Type = "oneshot";
          User = "gazette";
          Group = "gazette";
          ExecStart = "${gazette} %i";
          LoadCredential = [
            "miniflux-token:${config.sops.secrets.gazette-miniflux-token.path}"
            "tavily-key:${config.sops.secrets.tavily-api-key.path}"
          ];
          StateDirectory = "gazette";
          # nginx serves the pages from here.
          StateDirectoryMode = "0755";
          UMask = "0022";
          # A cold model load, a thinking model and a picture can take a while.
          TimeoutStartSec = "1h";
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
        };
      };

      systemd.timers.gazette = {
        description = "The Cosmos Gazette each morning";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # After the inbox filing at 2am, before anyone's up.
          OnCalendar = "*-*-* 05:30";
          Persistent = true;
          Unit = "gazette@auto.service";
        };
      };

      # The pages, on a local port that web.sites fronts, and that Miniflux reads the feed from.
      services.nginx.virtualHosts.gazette-local = {
        listen = [
          {
            addr = "127.0.0.1";
            inherit port;
          }
        ];
        root = "${state}/public";
        locations."= /healthz".return = "200 ok";
        locations."/".tryFiles = "$uri $uri.html $uri/ =404";
      };

      web.sites.gazette = {
        inherit port;
        healthPath = "/healthz";
        homepage = {
          name = "Gazette";
          group = "Apps";
          icon = "mdi-newspaper-variant-outline";
          description = "The town crier's daily paper";
        };
      };

      topology.self.services.gazette = {
        name = "Cosmos Gazette";
        info = "gazette.gatica.one";
        details.role.text = "Daily homelab paper, monthly reviews and a yearly Wrapped, written on nabu.";
      };
    };
}
