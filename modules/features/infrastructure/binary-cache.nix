# modules/features/infrastructure/binary-cache.nix
let
  url = "https://cache.gatica.one";
  cache = "cosmos";
in
{
  # The homelab's binary cache, on lugh: Attic at cache.gatica.one, cache "cosmos". Hosts pull from it without a token
  # (only NetBird peers nginx lets in can reach it); pushing takes a token signed with the server's key (attic-server-env).
  # Builds nobody has fetched for 60 days are dropped, so it holds what the hosts actually run, not just lugh's last week.
  flake.modules.nixos.binary-cache =
    { config, ... }:
    let
      port = 8199;
    in
    {
      sops.secrets.attic-server-env.sopsFile = ../../../secrets/${config.networking.hostName}.yaml;

      services.atticd = {
        enable = true;
        environmentFile = config.sops.secrets.attic-server-env.path;
        settings = {
          listen = "127.0.0.1:${toString port}";
          api-endpoint = "${url}/";
          allowed-hosts = [ "cache.gatica.one" ];
          garbage-collection = {
            interval = "12 hours";
            default-retention-period = "60 days";
          };
        };
      };

      # For the homelab map (modules/topology.nix).
      topology.self.services.attic = {
        name = "Attic";
        info = "cache.gatica.one";
        details.role.text = "Binary cache: what lugh and tenjin build, for every host to pull.";
      };

      web.sites.cache = {
        inherit port;
        homepage = {
          name = "Binary cache";
          group = "Infrastructure";
          icon = "nixos.png";
          description = "Attic: what lugh and tenjin build";
          path = "/${cache}/nix-cache-info";
        };
        # The other servers pull too (NetBird policy CosmosCache): each that imports cache-pull.
        peers = [
          "nabu"
          "kuebiko"
          "nisaba"
          "macuil"
        ];
        extraConfig = ''
          # Pushes upload whole NARs.
          client_max_body_size 0;
          proxy_request_buffering off;
          proxy_read_timeout 600s;
        '';
      };

      monitor = {
        units = [ "atticd" ];
        ports.attic = port;
      };
    };

  # Pushes every new path in this host's store to the cache as it appears; Attic skips what cache.nixos.org already has.
  # On lugh that catches everything it builds for the others; on tenjin, what it builds itself.
  flake.modules.nixos.cache-push =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      sops.secrets.attic-push-token.sopsFile = ../../../secrets/${config.networking.hostName}.yaml;

      systemd.services.attic-watch-store = {
        description = "Push new store paths to the binary cache";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        environment.XDG_CONFIG_HOME = "%t/attic-watch-store";
        # It waits out an unreachable cache (lugh down, or tenjin away from NetBird) instead of failing: a unit that fails
        # during a switch fails the activation, and nh then skips the boot entry.
        script = ''
          ${lib.getExe pkgs.attic-client} login --set-default ${cache} ${url} "$(< "$CREDENTIALS_DIRECTORY/token")"
          until ${lib.getExe pkgs.attic-client} watch-store --jobs 2 ${cache}:${cache}; do
            echo "Can't reach the cache; trying again in a minute."
            sleep 60
          done
        '';
        serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = "attic-watch-store";
          LoadCredential = "token:${config.sops.secrets.attic-push-token.path}";
          Restart = "always";
          RestartSec = 30;
          # It holds what it uploads in memory and doesn't give it back: on lugh it reached 25 GB after a day of
          # big builds (2026-11-22). Squeezed past 3 GB and restarted past 6; the daily push catches what a restart
          # misses.
          MemoryHigh = "3G";
          MemoryMax = "6G";
        };
      };

      # Once a day, the whole running system too: watch-store only sees paths that appear while it runs, so this catches
      # what it missed (built before it started, or while the cache was unreachable) before lugh's GC drops it. What the
      # cache already has is skipped, so most days it uploads next to nothing. An unreachable cache skips the day.
      systemd.services.attic-push-system = {
        description = "Push the running system to the binary cache";
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        environment.XDG_CONFIG_HOME = "%t/attic-push-system";
        script = ''
          if ! ${lib.getExe pkgs.curl} -sf --max-time 10 -o /dev/null ${url}/${cache}/nix-cache-info; then
            echo "Can't reach the cache; skipping today."
            exit 0
          fi
          ${lib.getExe pkgs.attic-client} login --set-default ${cache} ${url} "$(< "$CREDENTIALS_DIRECTORY/token")"
          ${lib.getExe pkgs.attic-client} push ${cache}:${cache} /run/current-system
        '';
        serviceConfig = {
          Type = "oneshot";
          DynamicUser = true;
          RuntimeDirectory = "attic-push-system";
          LoadCredential = "token:${config.sops.secrets.attic-push-token.path}";
        };
      };

      systemd.timers.attic-push-system = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "daily";
          RandomizedDelaySec = "1h";
          # A laptop asleep at midnight pushes when it wakes, and a fresh boot pushes soon after.
          Persistent = true;
          OnBootSec = "15min";
        };
      };

      monitor.units = [ "attic-watch-store" ];
    };

  # Pulls from the cache before building; cache.nixos.org stays first. A short timeout, so a down lugh only costs a few
  # seconds before Nix builds or goes elsewhere.
  flake.modules.nixos.cache-pull = {
    nix.settings = {
      extra-substituters = [ "${url}/${cache}" ];
      extra-trusted-public-keys = [ "cosmos:Aq7eiOMuPeIYeXtzhFVzsTKzrJOsX4IRvQyc/PR0NoI=" ];
      connect-timeout = 5;
      fallback = true;
    };
  };
}
