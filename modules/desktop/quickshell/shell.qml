// The shell's entry point. Only the two remaining dashboards (station, lab) are hosted here until
// moved into cosmos-shell.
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

    StationPanel {
        screen: Quickshell.screens[0]
    }
    LabPanel {
        screen: Quickshell.screens[0]
    }
}
