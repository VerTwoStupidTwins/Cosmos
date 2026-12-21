# modules/desktop/plymouth.nix
# The desktops booted to a black screen while the kernel log scrolled past it; Plymouth covers that with a
# splash instead. It hangs off nixos.desktop, so brigid, tenjin and odin get it and macuil (a handheld, no
# desktop import) keeps its plain console.
{
  flake.modules.nixos.desktop = {
    # The theme is Stylix's plymouth target, already enabled on these hosts: it paints the splash in the
    # wallpaper's dark palette with the Nix snowflake, matching the rest of the desktop — so enabling
    # Plymouth here needs no theme of its own. To use one of nixpkgs' bundled themes instead (spinner,
    # bgrt, spinfinity, catppuccin-*), turn that target off and set boot.plymouth.theme; bgrt wants an OEM
    # BGRT logo these machines don't have, so spinner would be the fallback there. adi1090x-plymouth-themes
    # has many more, via boot.plymouth.themePackages.
    boot.plymouth.enable = true;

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
