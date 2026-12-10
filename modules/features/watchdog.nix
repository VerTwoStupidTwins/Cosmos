# modules/features/watchdog.nix
# The chipset's hardware watchdog, so a host whose kernel freezes resets itself instead of waiting for someone to press
# the button. nabu froze on 2026-12-10 during an Avalon test on the 7900 XT and stayed down until someone was home.
{
  flake.modules.nixos.watchdog = {
    # systemd pets the timer every 15 s; if the kernel stops scheduling it for 30 s, the board resets. It only catches
    # a frozen kernel: a hung GPU job with the kernel still running keeps systemd alive and needs no reset.
    # RebootWatchdogSec keeps its default (10 min), which already covers a shutdown that hangs.
    systemd.settings.Manager.RuntimeWatchdogSec = "30s";

    boot.kernel.sysctl = {
      # A soft lockup (a CPU stuck in the kernel) becomes a panic, and a panic reboots after 10 s rather than sitting
      # on a screen nobody sees. Hung-task panics stay off: bcachefs and NFS can legitimately block for minutes.
      "kernel.softlockup_panic" = 1;
      "kernel.panic" = 10;
    };
  };
}
