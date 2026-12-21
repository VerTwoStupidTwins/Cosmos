# modules/desktop/plymouth.nix
# The desktops booted to a black screen while the kernel log scrolled past it; Plymouth covers that with a
# splash instead — adi1090x's deus_ex, the owner's pick. It hangs off nixos.desktop, so brigid, tenjin and
# odin get it and macuil (a handheld, no desktop import) keeps its plain console.
{
  flake.modules.nixos.desktop =
    { pkgs, ... }:
    {
      # Stylix's plymouth target assigns boot.plymouth.theme outright (no mkDefault), so leaving it on would
      # conflict with an explicit theme rather than lose to it — and its themed splash is no longer the
      # wanted look either. With it off, this file is the one place the splash theme lives. selected_themes
      # keeps the package down to deus_ex instead of all ~524M of themes; switching again is a string swap
      # here (nixpkgs bundles spinner, bgrt and spinfinity too — bgrt wants an OEM BGRT logo these machines
      # lack, so spinner would be that fallback).
      stylix.targets.plymouth.enable = false;
      boot.plymouth = {
        enable = true;
        theme = "deus_ex";
        themePackages = [
          (pkgs.adi1090x-plymouth-themes.override { selected_themes = [ "deus_ex" ]; })
        ];
      };

      # Keep the console quiet so nothing scrolls past the splash: loglevel 3 leaves only emerg, alert and
      # crit on the VT (errors stay in the journal), and the rd.* settings silence udev in the initrd and
      # show unit status only when a job is slow or failed — so a stuck LVM or LUKS step still surfaces
      # instead of hiding behind the splash. The wiki recipe's initrd.verbose = false no longer exists
      # (scripted initrd was removed from nixpkgs), and "quiet" would only repeat what loglevel=3 does.
      boot.consoleLogLevel = 3;
      boot.kernelParams = [
        "rd.udev.log_level=3"
        "rd.systemd.show_status=auto"
      ];
    };
}
