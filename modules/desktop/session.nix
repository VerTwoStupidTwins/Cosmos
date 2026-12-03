{
  flake.modules.nixos.desktop = {
    security.rtkit.enable = true;

    services.pipewire = {
      enable = true;
      alsa.enable = true;
      pulse.enable = true;
      wireplumber.enable = true;
    };

    # Login: greetd running ReGreet (Rust, GTK4) in cage. Stylix's regreet target gives it the wallpaper, fonts and
    # adw-gtk3; its colours are the build's palette, since the greeter runs before the session's matugen colours
    # exist. greetd goes through the `login` PAM stack, so gnome-keyring still unlocks at login. ReGreet remembers
    # the last user and session in /var/lib/regreet. If it ever fails to come up, Ctrl+Alt+F2 gives a TTY login.
    services.displayManager.regreet = {
      enable = true;
      settings.widget.clock.format = "%A %d %B  %H:%M";
    };
    # Rounded, as the rest of the desktop is heading (Material 3).
    stylix.targets.regreet.extraCss = ''
      frame, entry, button, combobox, popover > contents { border-radius: 16px; }
    '';
  };
}
