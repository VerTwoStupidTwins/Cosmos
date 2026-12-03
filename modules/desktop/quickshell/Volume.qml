// The default output. Scroll to change the volume, right click to mute, left click for wiremix in a
// floating terminal, middle click for pavucontrol.
import QtQuick
import Quickshell
import Quickshell.Services.Pipewire

Readout {
    id: root

    readonly property var sink: Pipewire.defaultAudioSink
    readonly property bool ready: sink?.audio != null
    readonly property real volume: ready ? sink.audio.volume : 0
    readonly property bool muted: !ready || sink.audio.muted

    tag: "VOL"
    value: muted ? 0 : volume
    reading: muted ? "MUTE" : String(Math.round(volume * 100)).padStart(3, "0")
    tone: muted ? Theme.muted : Theme.accent

    // Pipewire only fills in a node's audio properties while something tracks it.
    PwObjectTracker {
        objects: root.sink ? [root.sink] : []
    }

    // Mute and scroll go through swayosd, so its OSD shows the change.
    onPressed: button => {
        if (button === Qt.RightButton) {
            Quickshell.execDetached([Config.swayosdClient, "--output-volume", "mute-toggle"]);
        } else if (button === Qt.LeftButton) {
            Quickshell.execDetached([Config.tuiPanel, "audio"]);
        } else if (button === Qt.MiddleButton) {
            Quickshell.execDetached([Config.pavucontrol]);
        }
    }
    onScrolled: delta => {
        Quickshell.execDetached([Config.swayosdClient, "--max-volume", "100", "--output-volume", delta > 0 ? "+5" : "-5"]);
    }
}
