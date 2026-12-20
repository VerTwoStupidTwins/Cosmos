//! On-demand backends for the Quick Settings panel (Audio, Network, Bluetooth, Brightness) and their
//! standalone GUI fallbacks (`pwvucontrol`, `nm-connection-editor`, `overskride`). Nothing here polls in the
//! background: snapshots are fetched only when the panel is open or an action runs.

use std::collections::{HashMap, HashSet};
use std::process::Command;
use std::thread;

use relm4::gtk::prelude::*;
use relm4::gtk::{gio, glib};

// ---- Audio (pactl JSON + wpctl) ------------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AudioSnapshot {
    pub sinks: Vec<AudioDevice>,
    pub sources: Vec<AudioDevice>,
    pub streams: Vec<AudioStream>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioDevice {
    pub name: String,
    pub description: String,
    pub volume: u32,
    pub muted: bool,
    pub is_default: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioStream {
    pub index: u32,
    pub app: String,
    pub media: String,
    pub volume: u32,
    pub muted: bool,
}

pub fn fetch_audio(on_done: impl FnOnce(AudioSnapshot) + 'static) {
    let (tx, rx) = std::sync::mpsc::channel();
    thread::spawn(move || {
        let _ = tx.send(read_audio_snapshot());
    });
    glib::spawn_future_local(async move {
        let snap = poll_mpsc(rx).await;
        if let Some(snap) = snap {
            on_done(snap);
        }
    });
}

fn read_audio_snapshot() -> AudioSnapshot {
    let default_sink = run_stdout("pactl", &["get-default-sink"]).unwrap_or_default();
    let default_source = run_stdout("pactl", &["get-default-source"]).unwrap_or_default();

    let sinks = parse_devices(
        &run_stdout("pactl", &["-f", "json", "list", "sinks"]).unwrap_or_default(),
        default_sink.trim(),
        false,
    );
    let sources = parse_devices(
        &run_stdout("pactl", &["-f", "json", "list", "sources"]).unwrap_or_default(),
        default_source.trim(),
        true,
    );
    let streams = parse_streams(
        &run_stdout("pactl", &["-f", "json", "list", "sink-inputs"]).unwrap_or_default(),
    );

    AudioSnapshot {
        sinks,
        sources,
        streams,
    }
}

fn parse_devices(json: &str, default_name: &str, skip_monitors: bool) -> Vec<AudioDevice> {
    let Ok(arr) = serde_json::from_str::<Vec<serde_json::Value>>(json) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in arr {
        let name = item["name"].as_str().unwrap_or("").to_owned();
        if name.is_empty() || (skip_monitors && name.ends_with(".monitor")) {
            continue;
        }
        let description = item["description"]
            .as_str()
            .filter(|s| !s.is_empty())
            .unwrap_or(&name)
            .to_owned();
        let muted = item["mute"].as_bool().unwrap_or(false);
        let volume = parse_pactl_volume(&item["volume"]);
        let is_default = name == default_name;
        out.push(AudioDevice {
            name,
            description,
            volume,
            muted,
            is_default,
        });
    }
    out.sort_by(|a, b| {
        b.is_default
            .cmp(&a.is_default)
            .then_with(|| a.description.cmp(&b.description))
    });
    out
}

fn parse_streams(json: &str) -> Vec<AudioStream> {
    let Ok(arr) = serde_json::from_str::<Vec<serde_json::Value>>(json) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in arr {
        let Some(index) = item["index"].as_u64().map(|n| n as u32) else {
            continue;
        };
        let props = &item["properties"];
        let app = props["application.name"]
            .as_str()
            .or_else(|| props["node.name"].as_str())
            .unwrap_or("App")
            .trim()
            .to_owned();
        let media = props["media.name"].as_str().unwrap_or("").trim().to_owned();
        let muted = item["mute"].as_bool().unwrap_or(false);
        let volume = parse_pactl_volume(&item["volume"]);
        out.push(AudioStream {
            index,
            app,
            media,
            volume,
            muted,
        });
    }
    out
}

/// Extracts the first channel's `"value_percent": "65%"` from `pactl -f json` volume maps.
fn parse_pactl_volume(vol: &serde_json::Value) -> u32 {
    let Some(map) = vol.as_object() else {
        return 0;
    };
    for channel in map.values() {
        if let Some(pct) = channel["value_percent"].as_str()
            && let Ok(n) = pct.trim_end_matches('%').trim().parse::<u32>()
        {
            return n;
        }
    }
    0
}

pub fn set_default_sink_volume(percent: u32) {
    let clamped = percent.min(100);
    let val = format!("{:.2}", clamped as f64 / 100.0);
    crate::spawn_detached(&["wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", &val]);
}

pub fn toggle_default_sink_mute(on_done: impl FnOnce() + 'static) {
    crate::spawn_detached_then(
        &["wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "toggle"],
        on_done,
    );
}

pub fn set_default_sink(name: &str, on_done: impl FnOnce() + 'static) {
    crate::spawn_detached_then(&["pactl", "set-default-sink", name], on_done);
}

pub fn set_default_source_volume(percent: u32) {
    let clamped = percent.min(100);
    let val = format!("{:.2}", clamped as f64 / 100.0);
    crate::spawn_detached(&["wpctl", "set-volume", "@DEFAULT_AUDIO_SOURCE@", &val]);
}

pub fn toggle_default_source_mute(on_done: impl FnOnce() + 'static) {
    crate::spawn_detached_then(
        &["wpctl", "set-mute", "@DEFAULT_AUDIO_SOURCE@", "toggle"],
        on_done,
    );
}

pub fn set_default_source(name: &str, on_done: impl FnOnce() + 'static) {
    crate::spawn_detached_then(&["pactl", "set-default-source", name], on_done);
}

pub fn set_stream_volume(index: u32, percent: u32) {
    let idx = index.to_string();
    let pct = format!("{}%", percent.min(100));
    crate::spawn_detached(&["pactl", "set-sink-input-volume", &idx, &pct]);
}

pub fn toggle_stream_mute(index: u32, on_done: impl FnOnce() + 'static) {
    let idx = index.to_string();
    crate::spawn_detached_then(&["pactl", "set-sink-input-mute", &idx, "toggle"], on_done);
}

pub fn set_brightness_percent(percent: u32) {
    let pct = format!("{}%", percent.clamp(5, 100));
    crate::spawn_detached(&["brightnessctl", "--quiet", "--class=backlight", "set", &pct]);
}

// ---- Network (nmcli) -----------------------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NetworkSnapshot {
    pub wifi_enabled: bool,
    pub active_wired: Option<String>,
    pub networks: Vec<WifiNetwork>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WifiNetwork {
    pub ssid: String,
    pub signal: u8,
    pub secured: bool,
    pub in_use: bool,
    pub saved: bool,
}

pub fn fetch_network(rescan: bool, on_done: impl FnOnce(NetworkSnapshot) + 'static) {
    let (tx, rx) = std::sync::mpsc::channel();
    thread::spawn(move || {
        if rescan {
            let _ = Command::new("nmcli")
                .args(["device", "wifi", "rescan"])
                .status();
        }
        let _ = tx.send(read_network_snapshot());
    });
    glib::spawn_future_local(async move {
        if let Some(snap) = poll_mpsc(rx).await {
            on_done(snap);
        }
    });
}

fn read_network_snapshot() -> NetworkSnapshot {
    let wifi_enabled =
        run_stdout("nmcli", &["radio", "wifi"]).is_some_and(|s| s.trim() == "enabled");

    // Find saved Wi-Fi connection names so clicking a known network connects without asking for a password.
    let saved: HashSet<String> =
        run_stdout("nmcli", &["-t", "-f", "NAME,TYPE", "connection", "show"])
            .unwrap_or_default()
            .lines()
            .filter_map(|line| {
                let parts = split_nmcli_escaped(line);
                if parts.len() >= 2 && parts[1] == "802-11-wireless" {
                    Some(parts[0].clone())
                } else {
                    None
                }
            })
            .collect();

    let active_wired = run_stdout(
        "nmcli",
        &["-t", "-f", "NAME,TYPE", "connection", "show", "--active"],
    )
    .unwrap_or_default()
    .lines()
    .find_map(|line| {
        let parts = split_nmcli_escaped(line);
        if parts.len() >= 2 && parts[1] == "802-3-ethernet" {
            Some(parts[0].clone())
        } else {
            None
        }
    });

    let mut by_ssid: HashMap<String, WifiNetwork> = HashMap::new();
    if wifi_enabled {
        let raw = run_stdout(
            "nmcli",
            &[
                "-t",
                "-f",
                "IN-USE,SIGNAL,SECURITY,SSID",
                "device",
                "wifi",
                "list",
                "--rescan",
                "no",
            ],
        )
        .unwrap_or_default();
        for line in raw.lines() {
            let parts = split_nmcli_escaped(line);
            if parts.len() < 4 {
                continue;
            }
            let ssid = parts[3].trim().to_owned();
            if ssid.is_empty() {
                continue;
            }
            let in_use = parts[0].trim() == "*";
            let signal = parts[1].trim().parse::<u8>().unwrap_or(0);
            let sec = parts[2].trim();
            let secured = !sec.is_empty() && sec != "--";
            let is_saved = saved.contains(&ssid);

            let entry = WifiNetwork {
                ssid: ssid.clone(),
                signal,
                secured,
                in_use,
                saved: is_saved,
            };
            match by_ssid.get(&ssid) {
                Some(existing) if existing.in_use && !in_use => {}
                Some(existing) if existing.in_use == in_use && existing.signal >= signal => {}
                _ => {
                    by_ssid.insert(ssid, entry);
                }
            }
        }
    }

    let mut networks: Vec<WifiNetwork> = by_ssid.into_values().collect();
    networks.sort_by(|a, b| {
        b.in_use
            .cmp(&a.in_use)
            .then_with(|| b.saved.cmp(&a.saved))
            .then_with(|| b.signal.cmp(&a.signal))
            .then_with(|| a.ssid.cmp(&b.ssid))
    });

    NetworkSnapshot {
        wifi_enabled,
        active_wired,
        networks,
    }
}

/// Splits `nmcli -t` colon-delimited lines, handling `\:` escapes inside SSIDs.
fn split_nmcli_escaped(line: &str) -> Vec<String> {
    let mut fields = Vec::new();
    let mut cur = String::new();
    let mut chars = line.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            if let Some(next) = chars.next() {
                cur.push(next);
            }
        } else if c == ':' {
            fields.push(std::mem::take(&mut cur));
        } else {
            cur.push(c);
        }
    }
    fields.push(cur);
    fields
}

pub fn set_wifi_enabled(on: bool, on_done: impl FnOnce() + 'static) {
    crate::spawn_detached_then(
        &["nmcli", "radio", "wifi", if on { "on" } else { "off" }],
        on_done,
    );
}

pub fn connect_wifi(
    ssid: String,
    password: Option<String>,
    saved: bool,
    on_done: impl FnOnce(Result<(), String>) + 'static,
) {
    let (tx, rx) = std::sync::mpsc::channel();
    thread::spawn(move || {
        let res = if saved && password.is_none() {
            run_nmcli(&["connection", "up", "id", &ssid])
                .or_else(|_| run_nmcli(&["device", "wifi", "connect", &ssid]))
        } else if let Some(pw) = password {
            run_nmcli(&["device", "wifi", "connect", &ssid, "password", &pw])
        } else {
            run_nmcli(&["device", "wifi", "connect", &ssid])
        };
        let _ = tx.send(res);
    });
    glib::spawn_future_local(async move {
        if let Some(res) = poll_mpsc(rx).await {
            on_done(res);
        }
    });
}

pub fn disconnect_wifi(ssid: &str, on_done: impl FnOnce() + 'static) {
    crate::spawn_detached_then(&["nmcli", "connection", "down", "id", ssid], on_done);
}

pub fn forget_wifi(ssid: &str, on_done: impl FnOnce() + 'static) {
    crate::spawn_detached_then(&["nmcli", "connection", "delete", "id", ssid], on_done);
}

fn run_nmcli(args: &[&str]) -> Result<(), String> {
    let out = Command::new("nmcli")
        .args(args)
        .output()
        .map_err(|e| e.to_string())?;
    if out.status.success() {
        Ok(())
    } else {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_owned();
        Err(if err.is_empty() {
            "Connection failed".into()
        } else {
            err
        })
    }
}

// ---- Bluetooth (BlueZ over system D-Bus) ---------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BluetoothSnapshot {
    pub adapter_path: Option<String>,
    pub powered: bool,
    pub discovering: bool,
    pub devices: Vec<BtDevice>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BtDevice {
    pub path: String,
    pub name: String,
    pub icon: String,
    pub paired: bool,
    pub connected: bool,
    pub battery: Option<u8>,
}

pub fn fetch_bluetooth(on_done: impl FnOnce(BluetoothSnapshot) + 'static) {
    glib::spawn_future_local(async move {
        let snap = read_bluetooth_snapshot().await;
        on_done(snap);
    });
}

async fn read_bluetooth_snapshot() -> BluetoothSnapshot {
    let Ok(manager) = gio::DBusObjectManagerClient::new_for_bus_future(
        gio::BusType::System,
        gio::DBusObjectManagerClientFlags::DO_NOT_AUTO_START,
        "org.bluez",
        "/",
    )
    .await
    else {
        return BluetoothSnapshot::default();
    };
    if manager.name_owner().is_none() {
        return BluetoothSnapshot::default();
    }

    let mut adapter_path = None;
    let mut powered = false;
    let mut discovering = false;
    let mut devices = Vec::new();

    for obj in manager.objects() {
        if let Some(iface) = gio::prelude::DBusObjectExt::interface(&obj, "org.bluez.Adapter1")
            && let Ok(proxy) = iface.downcast::<gio::DBusProxy>()
            && adapter_path.is_none()
        {
            adapter_path = Some(gio::prelude::DBusObjectExt::object_path(&obj).to_string());
            powered = proxy
                .cached_property("Powered")
                .and_then(|v| v.get::<bool>())
                .unwrap_or(false);
            discovering = proxy
                .cached_property("Discovering")
                .and_then(|v| v.get::<bool>())
                .unwrap_or(false);
        }

        if let Some(iface) = gio::prelude::DBusObjectExt::interface(&obj, "org.bluez.Device1")
            && let Ok(proxy) = iface.downcast::<gio::DBusProxy>()
        {
            let name = proxy
                .cached_property("Alias")
                .and_then(|v| v.get::<String>())
                .or_else(|| {
                    proxy
                        .cached_property("Name")
                        .and_then(|v| v.get::<String>())
                })
                .unwrap_or_default();
            let paired = proxy
                .cached_property("Paired")
                .and_then(|v| v.get::<bool>())
                .unwrap_or(false);
            let connected = proxy
                .cached_property("Connected")
                .and_then(|v| v.get::<bool>())
                .unwrap_or(false);
            // Skip unnamed BLE advertisements unless paired or connected.
            if name.trim().is_empty() && !paired && !connected {
                continue;
            }
            let icon = proxy
                .cached_property("Icon")
                .and_then(|v| v.get::<String>())
                .unwrap_or_default();
            let battery = gio::prelude::DBusObjectExt::interface(&obj, "org.bluez.Battery1")
                .and_then(|i| i.downcast::<gio::DBusProxy>().ok())
                .and_then(|p| p.cached_property("Percentage"))
                .and_then(|v| v.get::<u8>());
            devices.push(BtDevice {
                path: gio::prelude::DBusObjectExt::object_path(&obj).to_string(),
                name: if name.trim().is_empty() {
                    "Bluetooth Device".into()
                } else {
                    name
                },
                icon,
                paired,
                connected,
                battery,
            });
        }
    }

    devices.sort_by(|a, b| {
        b.connected
            .cmp(&a.connected)
            .then_with(|| b.paired.cmp(&a.paired))
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });

    BluetoothSnapshot {
        adapter_path,
        powered,
        discovering,
        devices,
    }
}

pub fn set_bt_powered(adapter_path: String, on: bool, on_done: impl FnOnce() + 'static) {
    glib::spawn_future_local(async move {
        if let Ok(bus) = gio::bus_get_future(gio::BusType::System).await {
            let val = glib::Variant::from_variant(&on.to_variant());
            let _ = bus
                .call_future(
                    Some("org.bluez"),
                    &adapter_path,
                    "org.freedesktop.DBus.Properties",
                    "Set",
                    Some(&("org.bluez.Adapter1", "Powered", val).to_variant()),
                    None,
                    gio::DBusCallFlags::NONE,
                    3000,
                )
                .await;
        }
        on_done();
    });
}

pub fn set_bt_discovery(adapter_path: String, on: bool, on_done: impl FnOnce() + 'static) {
    glib::spawn_future_local(async move {
        if let Ok(bus) = gio::bus_get_future(gio::BusType::System).await {
            let method = if on {
                "StartDiscovery"
            } else {
                "StopDiscovery"
            };
            let _ = bus
                .call_future(
                    Some("org.bluez"),
                    &adapter_path,
                    "org.bluez.Adapter1",
                    method,
                    None,
                    None,
                    gio::DBusCallFlags::NONE,
                    3000,
                )
                .await;
        }
        on_done();
    });
}

pub fn bt_toggle_device(
    device_path: String,
    paired: bool,
    connected: bool,
    on_done: impl FnOnce(Result<(), String>) + 'static,
) {
    glib::spawn_future_local(async move {
        let res = bt_toggle_device_inner(&device_path, paired, connected).await;
        on_done(res);
    });
}

async fn bt_toggle_device_inner(
    device_path: &str,
    paired: bool,
    connected: bool,
) -> Result<(), String> {
    let bus = gio::bus_get_future(gio::BusType::System)
        .await
        .map_err(|e| e.to_string())?;
    if connected {
        bus.call_future(
            Some("org.bluez"),
            device_path,
            "org.bluez.Device1",
            "Disconnect",
            None,
            None,
            gio::DBusCallFlags::NONE,
            10_000,
        )
        .await
        .map_err(|e| e.to_string())?;
        return Ok(());
    }
    if !paired {
        bus.call_future(
            Some("org.bluez"),
            device_path,
            "org.bluez.Device1",
            "Pair",
            None,
            None,
            gio::DBusCallFlags::NONE,
            25_000,
        )
        .await
        .map_err(|e| e.to_string())?;
        let val = glib::Variant::from_variant(&true.to_variant());
        let _ = bus
            .call_future(
                Some("org.bluez"),
                device_path,
                "org.freedesktop.DBus.Properties",
                "Set",
                Some(&("org.bluez.Device1", "Trusted", val).to_variant()),
                None,
                gio::DBusCallFlags::NONE,
                3000,
            )
            .await;
    }
    bus.call_future(
        Some("org.bluez"),
        device_path,
        "org.bluez.Device1",
        "Connect",
        None,
        None,
        gio::DBusCallFlags::NONE,
        15_000,
    )
    .await
    .map_err(|e| e.to_string())?;
    Ok(())
}

pub fn bt_forget_device(
    adapter_path: String,
    device_path: String,
    on_done: impl FnOnce() + 'static,
) {
    glib::spawn_future_local(async move {
        if let Ok(bus) = gio::bus_get_future(gio::BusType::System).await
            && let Ok(obj_path) = glib::variant::ObjectPath::try_from(device_path.as_str())
        {
            let _ = bus
                .call_future(
                    Some("org.bluez"),
                    &adapter_path,
                    "org.bluez.Adapter1",
                    "RemoveDevice",
                    Some(&(obj_path,).to_variant()),
                    None,
                    gio::DBusCallFlags::NONE,
                    5000,
                )
                .await;
        }
        on_done();
    });
}

pub fn bt_symbol(icon: &str) -> &'static str {
    match icon {
        "audio-headset" | "audio-headphones" => "headphones",
        "audio-card" | "multimedia-player" => "speaker",
        "input-keyboard" => "keyboard",
        "input-mouse" => "mouse",
        "input-gaming" => "sports_esports",
        "phone" => "smartphone",
        "computer" => "laptop_mac",
        _ => "bluetooth",
    }
}

// ---- GUI fallbacks (detached in app.slice so they survive cosmos-shell restarts) -----------------------------

pub fn launch_gui(program: &str) {
    crate::spawn_detached(&[
        "systemd-run",
        "--user",
        "--scope",
        "--collect",
        "--quiet",
        "--slice=app.slice",
        "--",
        program,
    ]);
}

// ---- Helpers -------------------------------------------------------------------------------------------------

fn run_stdout(cmd: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(cmd).args(args).output().ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

/// Awaits a one-shot `std::sync::mpsc::Receiver` on the GLib main loop without blocking GTK.
async fn poll_mpsc<T>(rx: std::sync::mpsc::Receiver<T>) -> Option<T> {
    loop {
        match rx.try_recv() {
            Ok(v) => return Some(v),
            Err(std::sync::mpsc::TryRecvError::Disconnected) => return None,
            Err(std::sync::mpsc::TryRecvError::Empty) => {
                glib::timeout_future(std::time::Duration::from_millis(20)).await;
            }
        }
    }
}
