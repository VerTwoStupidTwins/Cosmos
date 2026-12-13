# modules/desktop/host-ssh.nix
# cosmos-ssh://<host> links open kitty with an SSH session to that host: the homepage's host cards (homepage.nix) link
# there, so a click on a card is a shell on it. The browser hands the link to xdg-open, which asks once ("always allow"
# for the page).
#
# Any web page can make such a link, so the handler takes only the flake's own host names and builds the command
# itself: a name like "-oProxyCommand=..." would otherwise reach ssh as an option and run a command.
{ config, lib, ... }:
let
  hosts = builtins.attrNames config.hosts;
in
{
  flake.modules.nixos.desktop = {
    home-manager.sharedModules = [
      (
        { config, pkgs, ... }:
        let
          handler = pkgs.writeShellApplication {
            name = "cosmos-ssh";
            runtimeInputs = [ pkgs.libnotify ];
            text = ''
              host=''${1#cosmos-ssh://}
              host=''${host%%/*}
              case "$host" in
                ${lib.concatStringsSep "|" hosts}) ;;
                *)
                  notify-send "cosmos-ssh" "Not a Cosmos host: $host"
                  exit 1
                  ;;
              esac
              # A window in the running kitty, like every other terminal here (wayland.nix).
              exec ${config.programs.kitty.package}/bin/kitty --single-instance --title "ssh $host" \
                ssh "$host.netbird.cloud"
            '';
          };
        in
        {
          xdg.desktopEntries.cosmos-ssh = {
            name = "Cosmos SSH";
            comment = "A shell on a Cosmos host, from a cosmos-ssh:// link";
            exec = "${lib.getExe handler} %u";
            mimeType = [ "x-scheme-handler/cosmos-ssh" ];
            noDisplay = true;
            terminal = false;
          };
          xdg.mimeApps.defaultApplications."x-scheme-handler/cosmos-ssh" = "cosmos-ssh.desktop";
        }
      )
    ];
  };
}
