# modules/features/gazette.nix
{
  # The Cosmos Gazette at gazette.gatica.one (NetBird only): the homelab's news cried by a fantasy town crier
  # (gazette/gazette.py). Every morning a paper on yesterday: Prometheus's numbers, the Royal Decrees (the day's
  # commits to the Cosmos repo, from Forgejo) with births and obituaries for services that came or went, the AI
  # Dispatch (a Tavily news search, with the crier's commentary and now and then a prophecy he is later held to), an
  # almanac (Open-Meteo's forecast for the homepage's place, the moon), letters to the editor (from the hosts on
  # Wednesdays and Saturdays, and from the owner: notes in the vault's Letters folder, answered once each), and the
  # best unread items in Miniflux. On Sundays a cartoon of the week, on the 1st an illustrated review of last month,
  # on 1 January an illustrated Cosmos Wrapped. Every five minutes a check for breaking news: a critical alert starting,
  # or the house changing internet line. nabu's main model writes it and its image model draws.
  #
  # The editions are static files nginx serves, with an Atom feed Miniflux subscribes to on its own (Gazette
  # category), latest.json for the homepage's banner (homepage.js), and a push for each edition to ntfy's gazette
  # topic (subscribe to it in the phone's app).
  #
  # By hand, as root: `systemctl start gazette@daily-2026-11-28`, `gazette@weekly`, `gazette@monthly-2026-11`,
  # `gazette@wrapped-2026` (an early Wrapped counts this month so far), or `gazette@publish` to rebuild the pages.
  # Wrapped is built from the monthly numbers kept in /var/lib/gazette/stats, since Prometheus keeps only 90 days.
  #
  # Secrets: gazette-miniflux-token (Miniflux → Settings → API Keys), gazette-forgejo-token (read-only, the CI token),
  # gazette-ntfy-token (the gazette account in ntfy-env, publish to gazette only); Hermes' Tavily key; the homepage's
  # weather place. Without one, its section is left out and the paper still goes out.
  flake.modules.nixos.gazette =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      port = 8097;
      state = "/var/lib/gazette";
      local = "http://127.0.0.1:${toString port}";
      gazette = pkgs.writeShellScript "gazette" ''exec ${pkgs.python3.interpreter} ${./gazette/gazette.py} "$@"'';
      hostSecret = name: {
        sopsFile = ../../secrets/${config.networking.hostName}.yaml;
        inherit name;
      };
      notes = config.users.users ? notes;
      letters = "/var/lib/notes/vault/Letters";
    in
    {
      sops.secrets = {
        gazette-miniflux-token = hostSecret "gazette-miniflux-token";
        gazette-forgejo-token = hostSecret "gazette-forgejo-token";
        gazette-ntfy-token = hostSecret "gazette-ntfy-token";
        # The same web search key Hermes uses (hermes.nix), for the AI Dispatch and judging prophecies.
        tavily-api-key.sopsFile = ../../secrets/common.yaml;
      };

      users.users.gazette = {
        isSystemUser = true;
        group = "gazette";
        home = state;
      };
      users.groups.gazette = { };

      # Letters to the editor: a folder in the notes vault that the gazette user may read and nothing else (the vault
      # is the notes user's). Obsidian Sync brings new letters in; each run re-grants read on them, below.
      systemd.tmpfiles.rules = lib.mkIf notes [
        "d ${letters} 0750 notes notes -"
        "a+ /var/lib/notes - - - - u:gazette:--x"
        "a+ /var/lib/notes/vault - - - - u:gazette:--x"
      ];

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
          FORGEJO = "https://git.gatica.one";
          REPO = "twins/Cosmos";
          NTFY = "http://127.0.0.1:${toString config.web.sites.ntfy.port}";
          NTFY_TOPIC = "gazette";
          LETTERS = letters;
        };
        serviceConfig = {
          Type = "oneshot";
          User = "gazette";
          Group = "gazette";
          # As root, and not fatal: read on whatever letters Obsidian Sync has brought in since.
          ExecStartPre = lib.mkIf notes "-+${pkgs.acl}/bin/setfacl -R -m u:gazette:rX ${letters}";
          ExecStart = "${gazette} %i";
          LoadCredential = [
            "miniflux-token:${config.sops.secrets.gazette-miniflux-token.path}"
            "forgejo-token:${config.sops.secrets.gazette-forgejo-token.path}"
            "ntfy-token:${config.sops.secrets.gazette-ntfy-token.path}"
            "tavily-key:${config.sops.secrets.tavily-api-key.path}"
            # HOMEPAGE_VAR_WEATHER_LATITUDE/LONGITUDE, for the almanac's forecast (homepage.nix).
            "homepage-env:${config.sops.secrets.homepage-env.path}"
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

      # The breaking-news check: quiet (no model, no pages) unless something happened.
      systemd.timers.gazette-breaking = {
        description = "The Cosmos Gazette's breaking-news check";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*:0/5";
          Unit = "gazette@breaking.service";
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
        # The homepage's banner reads this from home.gatica.one.
        locations."= /latest.json".extraConfig = ''
          add_header Access-Control-Allow-Origin "https://home.gatica.one" always;
          add_header Cache-Control "no-cache" always;
        '';
        locations."/".tryFiles = "$uri $uri.html $uri/ =404";
      };

      web.sites.gazette = {
        inherit port;
        healthPath = "/healthz";
        homepage = {
          name = "Gazette";
          group = "Everyday";
          icon = "mdi-newspaper-variant-outline";
          description = "The town crier's daily paper";
        };
      };

      topology.self.services.gazette = {
        name = "Cosmos Gazette";
        info = "gazette.gatica.one";
        details.role.text = "Daily homelab paper, weekly cartoon, monthly reviews, a yearly Wrapped and breaking news, written on nabu.";
      };
    };
}
