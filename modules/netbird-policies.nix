# modules/netbird-policies.nix
# Who may reach what over NetBird: the groups and access policies of the (shared) NetBird account, as data. NetBird
# drops anything no policy allows, before the hosts' own firewalls see it, and its policies only ever allow, so no broad
# policy (NetBird's default "All", a group-wide all-to-all) may cover the homelab's hosts.
#
# CosmosAuditor compares this declaration to NetBird. Only entries marked managed can be changed by the
# separately approved writer on lugh (docs/netbird-management.md). From this declaration:
#   - the homelab map (modules/topology.nix) gains each host's groups and an "Access over NetBird" section;
#   - the agent's netbird_access tool, view "drift", compares it with the live account (missing, extra, changed), and
#     the morning check mentions any drift.

{ config, lib, ... }:
let
  inherit (lib) mkOption types;
in
{
  options.cosmos.netbird = {
    peers = mkOption {
      description = "The owner's peers and their NetBird IPs (stable per peer), for things that allow by address, like the private web sites.";
      type = types.attrsOf (types.submodule { options.ip = mkOption { type = types.str; }; });
    };

    # The addresses a private web site (web.sites.<name>.shared = false) answers: the owner's devices and lugh itself.
    privateSiteClients = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default =
        let
          cfg = config.cosmos.netbird;
          members = lib.unique (cfg.groups.CosmosAdmin.members ++ cfg.groups.CosmosInfra.members);
        in
        map (m: cfg.peers.${m}.ip) members;
    };

    groups = mkOption {
      description = "NetBird groups, by their name in the dashboard.";
      type = types.attrsOf (
        types.submodule {
          options = {
            members = mkOption {
              type = types.nullOr (types.listOf types.str);
              default = null;
              description = "Its peers, by NetBird peer name; null: not checked (someone else's group, or built in).";
            };
            known = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "For a group whose members aren't checked: the ones of ours known to be in it (for the map only).";
            };
            managed = lib.mkEnableOption "owner-approved NetBird management";
            owner = mkOption {
              type = types.str;
              default = "owner";
              description = "Whose it is: the owner's, the brother's, or NetBird's (built in).";
            };
            description = mkOption {
              type = types.str;
              default = "";
            };
          };
        }
      );
    };

    policies = mkOption {
      description = "NetBird access policies, by their name in the dashboard. Each is one rule.";
      type = types.attrsOf (
        types.submodule {
          options = {
            from = mkOption { type = types.listOf types.str; };
            to = mkOption { type = types.listOf types.str; };
            protocol = mkOption {
              type = types.enum [
                "all"
                "tcp"
                "udp"
                "icmp"
              ];
            };
            ports = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = "Destination ports; empty: all.";
            };
            bidirectional = mkOption {
              type = types.bool;
              default = false;
            };
            managed = lib.mkEnableOption "owner-approved NetBird management";
            owner = mkOption {
              type = types.str;
              default = "owner";
            };
            why = mkOption { type = types.str; };
            broad = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Set on a deliberately broad policy: why, and until when.";
            };
          };
        }
      );
    };
  };

  config.cosmos.netbird = {
    peers = {
      tenjin.ip = "100.94.61.153";
      brigid.ip = "100.94.128.187";
      akita.ip = "100.94.136.207";
      lugh.ip = "100.94.36.6";
      nabu.ip = "100.94.123.249";
      kuebiko.ip = "100.94.93.103";
      nisaba.ip = "100.94.69.175";
      boox.ip = "100.94.143.140";
      hestia.ip = "100.94.252.21";
      macuil.ip = "100.94.229.104";
      odin.ip = "100.94.232.106";
    };

    groups = {
      All = {
        owner = "NetBird";
        description = "built in: every peer; no policy may use it";
      };
      CosmosAdmin = {
        members = [
          "tenjin"
          "brigid"
          "odin"
          "akita"
        ];
        description = "the owner's devices: the desktops (odin, tenjin, brigid) and the phone (akita)";
      };
      CosmosServers = {
        members = [
          "lugh"
          "nabu"
          "kuebiko"
          "nisaba"
        ];
        description = "the homelab servers";
      };
      CosmosWatched = {
        members = [
          "lugh"
          "nabu"
          "kuebiko"
          "nisaba"
          "tenjin"
          "brigid"
          "odin"
        ];
        description = "hosts lugh monitors (metrics, logs)";
      };
      CosmosInfra = {
        members = [ "lugh" ];
        description = "the infrastructure server";
      };
      CosmosNvr = {
        managed = true;
        members = [ "kuebiko" ];
        description = "the camera recorder";
      };
      CosmosNas = {
        managed = true;
        members = [ "nisaba" ];
        description = "the NAS (nisaba): media, and later the backups";
      };
      CosmosReaders = {
        members = [ "boox" ];
        # No policy since Kavita went (2026-12-12): kept for the next book server, which lists "boox" in its peers.
        description = "the owner's reading devices (the Boox e-reader): no access while nothing serves books";
      };
      CosmosHandheld = {
        members = [ "macuil" ];
        # Not CosmosAdmin: a handheld that travels needs Wolf and the cache, not the run of the servers.
        description = "the owner's handheld (macuil, the ROG Ally X): streams from Wolf, pulls from the cache";
      };
      CosmosDesktop = {
        members = [
          "tenjin"
          "brigid"
          "odin"
        ];
        description = "the owner's desktops: odin (main laptop), tenjin (note-taking laptop) and brigid (at home)";
      };
      SharedNas = {
        members = [ "hestia" ];
        description = "the NAS shared with the brother (hestia), on the LAN but always reached over NetBird";
      };
      players = {
        description = "the owner's tabletop players' devices, joined with the players setup key (it puts them here); not checked, since they come and go";
      };
      Olympus = {
        owner = "brother";
        known = [ "hestia" ];
        description = "the brother's devices (hestia, the NAS, among them); his to change, so not checked";
      };
    };

    policies = {
      CosmosAdminAccess = {
        from = [ "CosmosAdmin" ];
        to = [ "CosmosServers" ];
        protocol = "all";
        why = "the desktops and the phone manage the servers: SSH, remote builds, the homelab plate, Grafana, ntfy, and Moonlight to Wolf";
      };
      CosmosDesktopSSH = {
        from = [ "CosmosDesktop" ];
        to = [ "CosmosDesktop" ];
        protocol = "tcp";
        ports = [ "22" ];
        bidirectional = true;
        why = "each desktop deploys to and reaches the other: rebuild-brigid from tenjin while away, rebuild-tenjin from brigid (deploy.nix)";
      };
      CosmosMetrics = {
        from = [ "CosmosInfra" ];
        to = [ "CosmosWatched" ];
        protocol = "tcp";
        ports = [
          "9100"
          "9633"
          "9835"
          "4000"
          "9152"
        ];
        why = "Prometheus on lugh scrapes the exporters (observed.nix), Blocky (4000, dns.nix) and the models' metrics (9152, llm/swap.nix)";
      };
      CosmosPing = {
        from = [ "CosmosInfra" ];
        to = [ "CosmosServers" ];
        protocol = "icmp";
        why = "lugh's blackbox ping probes (observability.nix)";
      };
      CosmosLogs = {
        from = [ "CosmosWatched" ];
        to = [ "CosmosInfra" ];
        protocol = "tcp";
        ports = [
          "3100"
          "4040"
          "4318"
        ];
        why = "Alloy pushes journals to Loki, CPU profiles to Pyroscope and Nix's traces to Tempo on lugh (observed.nix)";
      };
      CosmosModels = {
        from = [ "CosmosInfra" ];
        to = [ "CosmosServers" ];
        protocol = "tcp";
        ports = [ "8080" ];
        why = "the agent on lugh uses nabu's models (llama-swap)";
      };
      CosmosSubtitles = {
        from = [ "CosmosNas" ];
        to = [ "CosmosServers" ];
        protocol = "tcp";
        ports = [ "9000" ];
        why = "the anime Bazarr on nisaba asks nabu's subtitle service for subtitles no site has (subtitles.nix)";
      };
      CosmosDNS = {
        from = [
          "CosmosAdmin"
          "CosmosInfra"
          "CosmosReaders"
        ];
        to = [ "CosmosServers" ];
        protocol = "udp";
        ports = [ "5300" ];
        why = "the owner's devices and readers use Blocky on lugh and nabu (nameserver group Cosmos DNS, dns.nix; public DNS has only some *.gatica.one names); lugh probes both";
      };
      CosmosCache = {
        from = [
          "CosmosServers"
          "CosmosHandheld"
        ];
        to = [ "CosmosInfra" ];
        protocol = "tcp";
        ports = [ "443" ];
        why = "nabu, kuebiko, nisaba and macuil pull from the binary cache, cache.gatica.one on lugh (binary-cache.nix; nginx lets it in by web.sites.cache.peers)";
      };
      CosmosHandheldStream = {
        from = [ "CosmosHandheld" ];
        to = [ "CosmosInfra" ];
        protocol = "tcp";
        ports = [
          "47984"
          "47989"
          "48010"
        ];
        why = "Moonlight on macuil reaches Wolf on lugh: HTTPS and HTTP (pairing), RTSP (wolf.nix)";
      };
      CosmosHandheldStreamMedia = {
        from = [ "CosmosHandheld" ];
        to = [ "CosmosInfra" ];
        protocol = "udp";
        ports = [
          "47999"
          "48100"
          "48200"
        ];
        why = "Moonlight on macuil reaches Wolf on lugh: control, video and audio (wolf.nix)";
      };
      CosmosHandheldDeploy = {
        from = [ "CosmosDesktop" ];
        to = [ "CosmosHandheld" ];
        protocol = "tcp";
        ports = [ "22" ];
        why = "the desktops deploy to macuil (rebuild-macuil, deploy.nix)";
      };
      CosmosNasProxy = {
        from = [ "CosmosInfra" ];
        to = [ "SharedNas" ];
        protocol = "tcp";
        why = "lugh's nginx fronted hestia's web services; unused since Jellyfin and Seerr moved to nisaba (2026-12-03), to remove";
        broad = "all TCP until the mapped ports are settled (2026-11-22)";
      };
      CosmosNvrProxy = {
        managed = true;
        from = [ "CosmosInfra" ];
        to = [ "CosmosNvr" ];
        protocol = "tcp";
        ports = [ "80" ];
        why = "lugh's nginx serves Frigate on kuebiko as frigate.gatica.one (frigate.nix)";
      };
      CosmosMediaProxy = {
        managed = true;
        from = [ "CosmosInfra" ];
        to = [ "CosmosNas" ];
        protocol = "tcp";
        ports = [
          "5055"
          "6767"
          "6768"
          "6969"
          "7878"
          "7879"
          "8080"
          "8096"
          "8787"
          "8989"
          "8990"
          "8111"
          "9696"
        ];
        why = "lugh's nginx serves nisaba's media apps as <app>.gatica.one (media.nix): Jellyfin, Seerr, SABnzbd, Sonarr and Radarr (and their anime pair), Prowlarr, Bazarr (and its anime twin), Bookshelf, Shoko, Whisparr";
      };
      CosmosAgentSSH = {
        from = [ "CosmosInfra" ];
        to = [ "CosmosWatched" ];
        protocol = "tcp";
        ports = [ "22" ];
        why = "Hermes' hosts tool on lugh logs into each host's hermes-diag account for checks and approved fixes (base/hermes-remote.nix); that account takes only lugh's NetBird address and one key";
      };
      CosmosNasDirect = {
        from = [ "CosmosAdmin" ];
        to = [ "SharedNas" ];
        protocol = "tcp";
        why = "the owner's devices reach the NAS directly: NFS (2049), its admin pages";
        broad = "all TCP until the used ports are settled (2026-11-22)";
      };
      CosmosBackup = {
        from = [ "CosmosWatched" ];
        to = [ "CosmosNas" ];
        protocol = "tcp";
        ports = [ "22" ];
        why = "lugh, nabu, tenjin, brigid and odin push their nightly restic backups to nisaba over SFTP (backup.nix); nisaba never connects back";
      };
      CosmosSitesShared = {
        from = [ "Olympus" ];
        to = [ "CosmosInfra" ];
        protocol = "tcp";
        ports = [ "443" ];
        why = "the brother's devices reach the *.gatica.one sites on lugh, but nginx only lets them into the shared ones (the NAS's services; web.sites.<name>.shared): the others answer 403 to anyone but the owner's devices";
      };
      CosmosPlayers = {
        from = [ "players" ];
        to = [ "CosmosInfra" ];
        protocol = "tcp";
        ports = [
          "443"
          "25565"
        ];
        why = "players reach Foundry VTT (foundry.gatica.one, a shared site, modules/features/foundry.nix; nginx answers them 403 everywhere else) and the Minecraft server (mc.gatica.one, modules/features/minecraft.nix)";
      };
      "Homelab Access" = {
        from = [ "Olympus" ];
        to = [ "Olympus" ];
        protocol = "all";
        bidirectional = true;
        owner = "brother";
        why = "the brother's devices reach each other, the NAS (hestia) included: his NFS mounts";
      };
    };
  };
}
