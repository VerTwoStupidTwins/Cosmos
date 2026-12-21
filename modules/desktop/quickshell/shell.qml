// The shell's entry point. The top bar, Quick Settings, power menu, launcher, wallpaper picker,
// clipboard history, screenshot notifier, keyboard backlight and 2-in-1 tablet/pen helpers are all
// in cosmos-shell (Rust) now; this keeps only the four remaining pages (station, lab, media, drives).
import Quickshell
import Quickshell.Io

ShellRoot {
    // `qs -c bar ipc call station toggle`, for a keybind.
    IpcHandler {
        target: "station"

        function toggle(): void {
            Station.toggle();
        }
    }

    // `qs -c bar ipc call lab toggle` for the homelab page, Mod+B.
    IpcHandler {
        target: "lab"

        function toggle(): void {
            Homelab.toggle();
        }
    }

    // `qs -c bar ipc call media toggle` for the media plate, and play-pause / next / previous
    // for the player the bar follows.
    IpcHandler {
        target: "media"

        function toggle(): void {
            Media.toggle();
        }
        function playPause(): void {
            Media.active?.togglePlaying();
        }
        function next(): void {
            Media.active?.next();
        }
        function previous(): void {
            Media.active?.previous();
        }
    }

    // `qs -c bar ipc call drives toggle` for the drives plate.
    IpcHandler {
        target: "drives"

        function toggle(): void {
            Panels.toggle("drives");
        }
    }

    // The four pages still hosted here until Phase 3B moves them into cosmos-shell.
    StationPanel {
        screen: Quickshell.screens[0]
    }
    LabPanel {
        screen: Quickshell.screens[0]
    }
    MediaPanel {
        screen: Quickshell.screens[0]
    }
    DrivesPanel {
        screen: Quickshell.screens[0]
    }
}
