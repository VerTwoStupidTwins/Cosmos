// Notifications belong to SwayNotificationCenter (wayland.nix); this follows its state for the bar's LOG/DND
// readout and the tablet's top-edge swipe. `swaync-client --subscribe` prints one JSON line per change:
// a count of waiting notifications and the dnd, visible and inhibited flags. (No braces up here: Quickshell stops
// looking for the pragma at the first one, and the file would load as a plain type.)
pragma Singleton

import QtQuick
import Quickshell
import Quickshell.Io

Singleton {
    id: root

    property bool dnd: false
    // Whether swaync's notification centre is open.
    property bool logOpen: false
    // Notifications waiting in the centre.
    property int unread: 0

    function toggleDnd() {
        Quickshell.execDetached([Config.swayncClient, "--toggle-dnd", "--skip-wait"]);
    }

    function toggleLog() {
        Quickshell.execDetached([Config.swayncClient, "--toggle-panel", "--skip-wait"]);
    }

    Process {
        id: follow
        running: true
        command: [Config.swayncClient, "--subscribe"]
        stdout: SplitParser {
            onRead: line => {
                try {
                    const s = JSON.parse(line);
                    root.dnd = !!s.dnd;
                    root.logOpen = !!s.visible;
                    root.unread = s.count ?? 0;
                } catch (e) {}
            }
        }
        // swaync restarting (a switch, a crash) ends the subscription; pick it up again.
        onExited: retry.start()
    }

    Timer {
        id: retry
        interval: 2000
        onTriggered: follow.running = true
    }
}
