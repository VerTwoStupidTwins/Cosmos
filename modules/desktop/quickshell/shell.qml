// The shell's entry point. The top bar, Quick Settings, power menu, launcher, wallpaper picker and
// clipboard history are in cosmos-shell (Rust) now; this keeps the remaining pages (station, lab,
// media, drives), screenshot/kbdlight helpers and the 2-in-1 tablet/pen bits.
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

    // `qs -c bar ipc call tablet rotation|keyboard` lock rotation or toggle the on-screen keyboard
    // in tablet mode; `toggle` pretends the laptop was folded (or unfolded), for testing.
    IpcHandler {
        target: "tablet"

        function rotation(): void {
            Tablet.toggleRotationLock();
        }
        function keyboard(): void {
            Tablet.toggleKeyboard();
        }
        function toggle(): void {
            Tablet.toggle();
        }
    }

    // The pen menu, on the first screen; it comes up as the stylus leaves its garage.
    PenMenu {
        screen: Quickshell.screens[0]
    }

    // `qs -c bar ipc call pen menu` brings the pen menu up (or down) by hand; `note` starts a new
    // drawing in the Notes vault, as the menu's NOTE does.
    IpcHandler {
        target: "pen"

        function menu(): void {
            Pen.toggleMenu();
        }
        function note(): void {
            Pen.note();
        }
    }

    // `qs -c bar ipc call drives toggle` for the drives plate.
    IpcHandler {
        target: "drives"

        function toggle(): void {
            Panels.toggle("drives");
        }
    }

    // Touch strips on the built-in screen's edges while folded into a tablet.
    EdgeSwipes {
        screen: Quickshell.screens.find(s => s.name === Tablet.output) ?? Quickshell.screens[0]
    }

    // The keyboard backlight: Alt + the brightness keys, dark when idle or folded.
    KbdLight {}

    // A notification for each screenshot niri takes; clicking it opens satty.
    Screenshots {}

    // The pages the bars used to host, opened by their keybinds (niri.kdl).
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
