# modules/hosts/macuil/system.nix
#
# An ASUS ROG Ally X (RC72LA: Ryzen Z1 Extreme, 24 GB, 1 TB): a handheld that boots into Steam's gaming mode, like a
# Steam Deck, with Plasma as its desktop mode. Named for Macuilxochitl, the Aztec god of games and play.
{
  config,
  inputs,
  lib,
  ...
}:
let
  nixos = config.flake.modules.nixos;
in
{
  cosmos.inventory.macuil = {
    description = "ASUS ROG Ally X (Z1 Extreme, 24 GB); handheld, Steam gaming mode";
    monitoring = "off";
  };

  hosts.macuil =
    { config, pkgs, ... }:
    {
      imports = [
        inputs.jovian.nixosModules.default
        nixos.systemd-boot
        nixos.cache-pull
        # Deployed from the desktops (rebuild-macuil, deploy.nix), built on lugh.
        nixos.build-target
      ];

      nixpkgs.hostPlatform = "x86_64-linux";
      # The report comes from the device at install (README.md); until then the host evaluates without it.
      hardware.facter.reportPath = lib.mkIf (builtins.pathExists ./facter.json) ./facter.json;
      system.stateVersion = "27.05";

      boot.initrd.services.lvm.enable = true;

      # Gaming mode at boot, as the owner, and Plasma when Steam's "Switch to Desktop" is picked: its on-screen
      # keyboard and touch handling suit a handheld better than niri. Jovian logs in through SDDM's autologin (and
      # relogins after desktop mode), so the desktop module's greetd stays out.
      jovian.steam = {
        enable = true;
        autoStart = true;
        user = "twins";
        desktopSession = "plasma";
      };
      # Steam's brightness and performance sliders, and amdgpu loaded early for a clean boot screen.
      jovian.hardware.has.amd.gpu = true;
      services.desktopManager.plasma6.enable = true;
      # Steam's "Switch to Desktop" still runs steamos-session-select, but Jovian only ships Valve's renamed
      # holo-session-select, so the switch did nothing ("command not found", 2026-12-19). The old name goes into the
      # package itself: gaming mode launches Jovian's own Steam, not programs.steam.package, so adding it through
      # programs.steam.extraPackages only reached desktop Steam.
      nixpkgs.overlays = [
        (_: prev: {
          jovianPackages = prev.jovianPackages.overrideScope (
            _: jprev: {
              holo-session-selection = jprev.holo-session-selection.overrideAttrs (old: {
                postInstall = (old.postInstall or "") + ''
                  ln -s holo-session-select $out/bin/steamos-session-select
                '';
              });
            }
          );
        })
      ];

      # The Ally X's controller, back buttons, TDP and RGB, with its overlay on the Armoury Crate button. Steam's own
      # performance panel only knows the Deck.
      services.handheld-daemon = {
        enable = true;
        user = "twins";
        adjustor.enable = true;
        # ASUS handhelds take their TDP through asus-wmi's ppt_* attributes, so the out-of-tree acpi_call module
        # (which often lags the latest kernel) isn't needed.
        adjustor.loadAcpiCallModule = false;
      };
      # TDP and power profiles are handheld-daemon's; power-profiles-daemon, which Plasma turns on, would fight it
      # over the same platform profile.
      services.power-profiles-daemon.enable = false;

      services.pipewire = {
        enable = true;
        pulse.enable = true;
        alsa.enable = true;
      };
      hardware.bluetooth.enable = true;

      # s2idle is the Ally X's only sleep, and it drains a few percent an hour. Suspend from gaming mode (which calls
      # plain suspend) goes on to hibernate after three hours, so a forgotten Ally doesn't come back flat.
      systemd.sleep.settings.Sleep.HibernateDelaySec = "3h";
      systemd.services.systemd-suspend.serviceConfig.ExecStart = [
        ""
        "${config.systemd.package}/lib/systemd/systemd-sleep suspend-then-hibernate"
      ];

      # Games streamed from lugh's Wolf over NetBird, added to Steam as a non-Steam game.
      environment.systemPackages = [ pkgs.moonlight-qt ];
    };
}
