# modules/features/infrastructure/netboot.nix
#
# Installing a new host over the network: lugh answers PXE boots on the home LAN with a minimal NixOS installer
# (pixiecore, alongside the router's DHCP rather than replacing it), and nixos-anywhere installs the host from this
# flake, disks (disko) and hardware report (nixos-facter) included.
#
# Off unless asked for, so no machine on the LAN that tries the network first boots an installer by surprise. To
# install, say, nisaba (its modules/hosts/nisaba/ with system.nix and disko.nix already written):
#
#   1. From a desktop: `netboot start` (it stops itself after two hours; `netboot status`, `netboot stop`).
#   2. Boot the new machine from the network (UEFI or legacy PXE). It comes up as "installer", with sshd and the
#      owner's key for root; the router's DHCP lease or the console shows its address.
#   3. From tenjin:
#        nix run nixpkgs#nixos-anywhere -- --flake .#nisaba --phases disko,install,reboot \
#          --generate-hardware-config nixos-facter modules/hosts/nisaba/facter.json root@<address>
#      It writes facter.json into the repo (commit it), partitions per disko.nix, installs and reboots.
#   4. `netboot stop` if it's still running.
{ inputs, ... }:
let
  # The installer: NixOS's minimal netboot image, with what this flake's hosts need to be installed.
  installer = inputs.nixpkgs.lib.nixosSystem {
    modules = [
      "${inputs.nixpkgs}/nixos/modules/installer/netboot/netboot-minimal.nix"
      (
        { lib, pkgs, ... }:
        {
          nixpkgs.hostPlatform = "x86_64-linux";
          # nixpkgs' make-initrd-ng.nix took an optional `symlinks ? { }` (2026-11-29, for systemd's initrd), but
          # makeInitrdNG is a callPackage, which fills it with the `symlinks` package instead; the netboot image doesn't
          # pass it, so its initrd failed ("invalid type: string ...-symlinks-1.4.3, expected a map") and lugh with it
          # (weekly update, 2026-12-20). Passing the default by hand fixes it; drop this once nixpkgs does.
          nixpkgs.overlays = [
            (_: prev: {
              makeInitrdNG =
                args:
                prev.makeInitrdNG (
                  lib.optionalAttrs (
                    (lib.functionArgs (import "${inputs.nixpkgs}/pkgs/build-support/kernel/make-initrd-ng.nix"))
                      ? symlinks
                  ) { symlinks = { }; }
                  // args
                );
            })
          ];
          networking.hostName = "installer";
          # The hosts' disks are bcachefs (disko.nix in each host).
          boot.supportedFilesystems.bcachefs = true;
          # No host uses ZFS: the stock image's support only adds size (and an evaluation warning on lugh).
          boot.supportedFilesystems.zfs = lib.mkForce false;
          # nixos-anywhere signs in as root with the owner's key (the same as users/twins.nix).
          services.openssh.enable = true;
          users.users.root.openssh.authorizedKeys.keys = [
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKa1QvCU/Rrvh44eY4UZT0qunJkwvNYqt7F5rrK7IJno"
          ];
          nix.settings.experimental-features = [
            "nix-command"
            "flakes"
          ];
          environment.systemPackages = with pkgs; [
            nixos-facter
            git
          ];
          system.stateVersion = "26.05";
        }
      )
    ];
  };
  build = installer.config.system.build;
in
{
  flake.modules.nixos.netboot =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.netboot;
    in
    {
      options.netboot.interface = lib.mkOption {
        type = lib.types.str;
        example = "enp4s0";
        description = "The wired LAN interface PXE requests arrive on; pixiecore's ports open there only.";
      };

      config = {
        services.pixiecore = {
          enable = true;
          mode = "boot";
          kernel = "${build.kernel}/bzImage";
          initrd = "${build.netbootRamdisk}/initrd";
          cmdLine = "init=${build.toplevel}/init ${toString installer.config.boot.kernelParams}";
          # nginx has 80; pixiecore serves the kernel and initrd over HTTP here instead.
          port = 8098;
          statusPort = 8098;
        };

        systemd.services.pixiecore = {
          # Started by hand only (see the top of this file), and gone again after two hours.
          wantedBy = lib.mkForce [ ];
          serviceConfig.ExecStartPost = "-+${pkgs.systemd}/bin/systemd-run --on-active=2h --unit=pixiecore-stop --collect ${pkgs.systemd}/bin/systemctl stop pixiecore.service";
        };

        # DHCP (proxy), TFTP and PXE on the LAN only; the HTTP port too.
        networking.firewall.interfaces.${cfg.interface} = {
          allowedUDPPorts = [
            67
            69
            4011
          ];
          allowedTCPPorts = [ config.services.pixiecore.port ];
        };

        topology.self.services.pixiecore = {
          name = "Netboot";
          info = "PXE installer on the LAN, on demand";
          details.role.text = "Boots new machines into a NixOS installer for nixos-anywhere (netboot.nix).";
        };
      };
    };

  # On the desktops (with rebuild-<host>, deploy.nix): `netboot start`, `netboot stop`, `netboot status`, run on lugh
  # over SSH (sudo asks for lugh's password).
  flake.modules.nixos.deploy.home-manager.users.twins.programs.fish.functions.netboot = {
    description = "PXE installer on lugh: netboot start|stop|status";
    body = ''
      switch "$argv[1]"
        case start
          ssh -t lugh "sudo systemctl start pixiecore && echo 'Netboot on: network-boot the new machine (stops itself in two hours).'"
        case stop
          ssh -t lugh "sudo systemctl stop pixiecore && echo 'Netboot off.'"
        case status ""
          ssh lugh "systemctl is-active pixiecore; systemctl list-timers pixiecore-stop --no-legend"
        case '*'
          echo "usage: netboot start|stop|status" >&2
          return 1
      end
    '';
  };
}
