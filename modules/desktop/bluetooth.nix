# modules/desktop/bluetooth.nix
# Pairing from the bar's BT plate (BluetoothPanel.qml), which has no agent of its own. Without one, and with the adapter
# not pairable (BlueZ only turns that on for an agent), a pairing ran but never bonded: no link key was kept, so headsets
# dropped straight off (2026-11-29, tenjin and brigid).
{
  flake.modules.nixos.desktop =
    { config, pkgs, ... }:
    {
      # Pairable is also what lets BlueZ bond (keep the keys), so keep it on rather than tied to an agent's lifetime.
      hardware.bluetooth.settings.General.AlwaysPairable = true;

      # A NoInputNoOutput agent: pairings started here (the bar, bluetoothctl) go through as "just works", which is what
      # headsets, mice and controllers use. A device asking to pair with us gets a yes/no nobody answers, so it times out
      # refused. Devices that need a PIN typed still go through bluetoothctl (the plate's SETTINGS).
      systemd.user.services.bluetooth-agent = {
        description = "Bluetooth pairing agent for the bar";
        wantedBy = [ "default.target" ];
        serviceConfig = {
          ExecStart = pkgs.writeShellScript "bluetooth-agent" ''
            { printf 'agent NoInputNoOutput\ndefault-agent\n'; exec ${pkgs.coreutils}/bin/sleep infinity; } |
              exec ${config.hardware.bluetooth.package}/bin/bluetoothctl
          '';
          Restart = "always";
          RestartSec = 5;
        };
      };
    };
}
