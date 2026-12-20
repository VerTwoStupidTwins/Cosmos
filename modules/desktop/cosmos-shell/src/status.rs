//! The right island's readings:
//! - Volume: PipeWire/WirePlumber via `pactl subscribe` + `wpctl get-volume` (falls back to 2 s polling without pactl).
//! - Brightness: sysfs `/sys/class/backlight` watched with `gio::FileMonitor` (+ immediate refresh after scroll and a
//!   lightweight 5 s sysfs fallback when a backlight exists; idle on desktops without one).
//! - Battery: UPower's `DisplayDevice` over D-Bus (`gio::DBusProxy`).
//! - Bluetooth: BlueZ's `ObjectManager` over D-Bus (`gio::DBusObjectManagerClient`).
//!
//! Changes go through swayosd-client, which shows its OSD as well.

use std::cell::RefCell;
use std::fs;
use std::io::{BufRead, BufReader, ErrorKind};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use relm4::Sender;
use relm4::gtk::prelude::*;
use relm4::gtk::{gio, glib};

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Status {
    /// 0-100 (can go past with boosting), or None without a sink.
    pub volume: Option<u32>,
    pub muted: bool,
    /// 0-100, or None without a backlight (brigid).
    pub brightness: Option<u32>,
    pub battery: Option<Battery>,
    pub bluetooth: Bluetooth,
}

impl Status {
    pub fn apply(&mut self, update: StatusUpdate) {
        match update {
            StatusUpdate::Volume { volume, muted } => {
                self.volume = volume;
                self.muted = muted;
            }
            StatusUpdate::Brightness(brightness) => self.brightness = brightness,
            StatusUpdate::Battery(battery) => self.battery = battery,
            StatusUpdate::Bluetooth(bluetooth) => self.bluetooth = bluetooth,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StatusUpdate {
    Volume { volume: Option<u32>, muted: bool },
    Brightness(Option<u32>),
    Battery(Option<Battery>),
    Bluetooth(Bluetooth),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Battery {
    pub percent: u32,
    pub charging: bool,
    pub full: bool,
    /// Seconds until full (while charging) or empty (while discharging), if UPower knows.
    pub time_remaining: Option<i64>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Bluetooth {
    /// No adapter, or bluetoothd isn't answering.
    #[default]
    Missing,
    Off,
    On,
    /// At least one connected device, sorted by name.
    Connected(Vec<String>),
}

thread_local! {
    static REFRESH_BRIGHTNESS: RefCell<Option<Rc<dyn Fn()>>> = const { RefCell::new(None) };
}

pub fn follow<M: Send + 'static>(tx: Sender<M>, wrap: fn(StatusUpdate) -> M) {
    watch_volume(tx.clone(), wrap);
    watch_brightness(tx.clone(), wrap);
    watch_battery(tx.clone(), wrap);
    watch_bluetooth(tx, wrap);
}

// ---- Volume (pactl subscribe + wpctl) ------------------------------------------------------------------------

fn watch_volume<M: Send + 'static>(tx: Sender<M>, wrap: fn(StatusUpdate) -> M) {
    thread::spawn(move || {
        let mut last = None;
        let mut emit = || {
            let now = read_volume();
            if last != Some(now) {
                last = Some(now);
                tx.emit(wrap(StatusUpdate::Volume {
                    volume: now.0,
                    muted: now.1,
                }));
            }
        };

        loop {
            emit();
            match Command::new("pactl")
                .arg("subscribe")
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(mut child) => {
                    if let Some(out) = child.stdout.take() {
                        for line in BufReader::new(out).lines().map_while(Result::ok) {
                            if line.contains(" on sink ") || line.contains(" on server ") {
                                emit();
                            }
                        }
                    }
                    let _ = child.wait();
                    thread::sleep(Duration::from_secs(2));
                }
                Err(e) if e.kind() == ErrorKind::NotFound => {
                    // Dev runs outside the Nix wrapper may lack pactl; fall back to light polling.
                    loop {
                        thread::sleep(Duration::from_secs(2));
                        emit();
                    }
                }
                Err(e) => {
                    eprintln!("couldn't run pactl subscribe: {e}");
                    thread::sleep(Duration::from_secs(2));
                }
            }
        }
    });
}

/// `wpctl get-volume` prints "Volume: 0.45" or "Volume: 0.45 [MUTED]".
fn read_volume() -> (Option<u32>, bool) {
    let Ok(out) = Command::new("wpctl")
        .args(["get-volume", "@DEFAULT_AUDIO_SINK@"])
        .output()
    else {
        return (None, false);
    };
    if !out.status.success() {
        return (None, false);
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let volume = text
        .split_whitespace()
        .nth(1)
        .and_then(|v| v.parse::<f64>().ok())
        .map(|v| (v * 100.0).round() as u32);
    (volume, text.contains("[MUTED]"))
}

// ---- Backlight brightness (sysfs) ----------------------------------------------------------------------------

fn watch_brightness<M: Send + 'static>(tx: Sender<M>, wrap: fn(StatusUpdate) -> M) {
    let Some(dir) = find_backlight() else {
        tx.emit(wrap(StatusUpdate::Brightness(None)));
        return;
    };

    let last = Rc::new(RefCell::new(None));
    let refresh: Rc<dyn Fn()> = {
        let dir = dir.clone();
        let last = last.clone();
        Rc::new(move || {
            let now = read_brightness_dir(&dir);
            if *last.borrow() != Some(now) {
                *last.borrow_mut() = Some(now);
                tx.emit(wrap(StatusUpdate::Brightness(now)));
            }
        })
    };

    refresh();
    REFRESH_BRIGHTNESS.with(|slot| *slot.borrow_mut() = Some(refresh.clone()));

    let file = gio::File::for_path(dir.join("brightness"));
    if let Ok(monitor) = file.monitor_file(gio::FileMonitorFlags::NONE, gio::Cancellable::NONE) {
        let r = refresh.clone();
        monitor.connect_changed(move |_, _, _, _| r());
        // The monitor stops when dropped; it lives as long as the bar.
        std::mem::forget(monitor);
    }

    // Fallback for firmware-driven brightness changes that bypass userspace sysfs writes.
    glib::timeout_add_local(Duration::from_secs(5), move || {
        refresh();
        glib::ControlFlow::Continue
    });
}

/// Picks a backlight deterministically, preferring raw > platform > firmware (as brightnessctl does).
fn find_backlight() -> Option<PathBuf> {
    let mut entries: Vec<(u8, String, PathBuf)> = fs::read_dir("/sys/class/backlight")
        .ok()?
        .filter_map(|e| e.ok())
        .map(|e| {
            let path = e.path();
            let kind = fs::read_to_string(path.join("type")).unwrap_or_default();
            let rank = match kind.trim() {
                "raw" => 0,
                "platform" => 1,
                "firmware" => 2,
                _ => 3,
            };
            (rank, e.file_name().to_string_lossy().into_owned(), path)
        })
        .collect();
    entries.sort_by(|a, b| (a.0, &a.1).cmp(&(b.0, &b.1)));
    entries.into_iter().next().map(|(_, _, p)| p)
}

fn read_number(path: &Path) -> Option<u64> {
    fs::read_to_string(path).ok()?.trim().parse().ok()
}

fn read_brightness_dir(dir: &Path) -> Option<u32> {
    let now = read_number(&dir.join("brightness"))?;
    let max = read_number(&dir.join("max_brightness"))?.max(1);
    Some(((now * 100 + max / 2) / max).min(100) as u32)
}

// ---- Battery (UPower DisplayDevice over D-Bus) ---------------------------------------------------------------

fn watch_battery<M: Send + 'static>(tx: Sender<M>, wrap: fn(StatusUpdate) -> M) {
    glib::spawn_future_local(async move {
        let proxy = match gio::DBusProxy::for_bus_future(
            gio::BusType::System,
            gio::DBusProxyFlags::NONE,
            None,
            "org.freedesktop.UPower",
            "/org/freedesktop/UPower/devices/DisplayDevice",
            "org.freedesktop.UPower.Device",
        )
        .await
        {
            Ok(p) => p,
            Err(e) => {
                eprintln!("UPower D-Bus proxy: {e}");
                return;
            }
        };

        let last = Arc::new(Mutex::new(None));
        let emit = Arc::new({
            let last = last.clone();
            move |p: &gio::DBusProxy| {
                let now = read_upower(p);
                let mut guard = last.lock().unwrap();
                if *guard != Some(now.clone()) {
                    *guard = Some(now.clone());
                    drop(guard);
                    tx.emit(wrap(StatusUpdate::Battery(now)));
                }
            }
        });

        emit(&proxy);
        let emit_props = emit.clone();
        proxy.connect_g_properties_changed(move |p, _, _| emit_props(p));
        proxy.connect_notify_local(Some("g-name-owner"), move |p, _| emit(p));
        // Keep the proxy alive for the lifetime of the bar.
        std::mem::forget(proxy);
    });
}

fn read_upower(proxy: &gio::DBusProxy) -> Option<Battery> {
    proxy.name_owner()?;
    let present = proxy
        .cached_property("IsPresent")
        .and_then(|v| v.get::<bool>())
        .unwrap_or(false);
    if !present {
        return None;
    }
    let percent = proxy
        .cached_property("Percentage")
        .and_then(|v| v.get::<f64>())?
        .round()
        .clamp(0.0, 100.0) as u32;
    // UPower DeviceState: 1 = Charging, 4 = Fully charged, 5 = Pending charge.
    let state = proxy
        .cached_property("State")
        .and_then(|v| v.get::<u32>())
        .unwrap_or(0);
    let charging = state == 1;
    let full = state == 4 || state == 5;
    let time_prop = if charging {
        "TimeToFull"
    } else {
        "TimeToEmpty"
    };
    let time_remaining = proxy
        .cached_property(time_prop)
        .and_then(|v| v.get::<i64>())
        .filter(|&s| s > 0);
    Some(Battery {
        percent,
        charging,
        full,
        time_remaining,
    })
}

/// "1 h 20 min", "45 min"; None when UPower doesn't know.
pub fn format_duration(seconds: i64) -> Option<String> {
    if seconds <= 0 {
        return None;
    }
    let minutes = (seconds + 30) / 60;
    Some(match (minutes / 60, minutes % 60) {
        (0, m) => format!("{m} min"),
        (h, 0) => format!("{h} h"),
        (h, m) => format!("{h} h {m} min"),
    })
}

// ---- Bluetooth (BlueZ ObjectManager over D-Bus) --------------------------------------------------------------

fn watch_bluetooth<M: Send + 'static>(tx: Sender<M>, wrap: fn(StatusUpdate) -> M) {
    glib::spawn_future_local(async move {
        let manager = match gio::DBusObjectManagerClient::new_for_bus_future(
            gio::BusType::System,
            gio::DBusObjectManagerClientFlags::NONE,
            "org.bluez",
            "/",
        )
        .await
        {
            Ok(m) => m,
            Err(e) => {
                eprintln!("BlueZ D-Bus object manager: {e}");
                return;
            }
        };

        let last = Arc::new(Mutex::new(None));
        let emit: Arc<dyn Fn(&gio::DBusObjectManagerClient) + Send + Sync> = Arc::new({
            let last = last.clone();
            move |m: &gio::DBusObjectManagerClient| {
                let now = read_bluez(m);
                let mut guard = last.lock().unwrap();
                if *guard != Some(now.clone()) {
                    *guard = Some(now.clone());
                    drop(guard);
                    tx.emit(wrap(StatusUpdate::Bluetooth(now)));
                }
            }
        });

        emit(&manager);
        let e = emit.clone();
        manager.connect_object_added(move |m, _| {
            if let Some(m) = m.downcast_ref::<gio::DBusObjectManagerClient>() {
                e(m);
            }
        });
        let e = emit.clone();
        manager.connect_object_removed(move |m, _| {
            if let Some(m) = m.downcast_ref::<gio::DBusObjectManagerClient>() {
                e(m);
            }
        });
        let e = emit.clone();
        manager.connect_interface_added(move |m, _, _| {
            if let Some(m) = m.downcast_ref::<gio::DBusObjectManagerClient>() {
                e(m);
            }
        });
        let e = emit.clone();
        manager.connect_interface_removed(move |m, _, _| {
            if let Some(m) = m.downcast_ref::<gio::DBusObjectManagerClient>() {
                e(m);
            }
        });
        let e = emit.clone();
        manager.connect_interface_proxy_properties_changed(move |m, _, _, _, _| e(m));
        let e = emit.clone();
        manager.connect_notify_local(Some("name-owner"), move |m, _| e(m));
        // Keep the manager alive for the lifetime of the bar.
        std::mem::forget(manager);
    });
}

fn read_bluez(manager: &gio::DBusObjectManagerClient) -> Bluetooth {
    if manager.name_owner().is_none() {
        return Bluetooth::Missing;
    }
    let mut has_adapter = false;
    let mut powered = false;
    let mut connected = Vec::new();

    for obj in manager.objects() {
        if let Some(iface) = gio::prelude::DBusObjectExt::interface(&obj, "org.bluez.Adapter1")
            && let Ok(proxy) = iface.downcast::<gio::DBusProxy>()
        {
            has_adapter = true;
            if proxy
                .cached_property("Powered")
                .and_then(|v| v.get::<bool>())
                == Some(true)
            {
                powered = true;
            }
        }
        if let Some(iface) = gio::prelude::DBusObjectExt::interface(&obj, "org.bluez.Device1")
            && let Ok(proxy) = iface.downcast::<gio::DBusProxy>()
            && proxy
                .cached_property("Connected")
                .and_then(|v| v.get::<bool>())
                == Some(true)
        {
            let name = proxy
                .cached_property("Alias")
                .and_then(|v| v.get::<String>())
                .or_else(|| {
                    proxy
                        .cached_property("Name")
                        .and_then(|v| v.get::<String>())
                })
                .unwrap_or_else(|| "Device".into());
            connected.push(name);
        }
    }

    if !has_adapter {
        Bluetooth::Missing
    } else if !powered {
        Bluetooth::Off
    } else if !connected.is_empty() {
        connected.sort();
        Bluetooth::Connected(connected)
    } else {
        Bluetooth::On
    }
}

// ---- Actions -------------------------------------------------------------------------------------------------

pub fn volume_step(up: bool) {
    let step = if up { "+5" } else { "-5" };
    crate::spawn_detached(&[
        "swayosd-client",
        "--max-volume",
        "100",
        "--output-volume",
        step,
    ]);
}

pub fn toggle_mute() {
    crate::spawn_detached(&["swayosd-client", "--output-volume", "mute-toggle"]);
}

pub fn brightness_step(up: bool) {
    let step = if up { "+5" } else { "-5" };
    crate::spawn_detached_then(&["swayosd-client", "--brightness", step], || {
        REFRESH_BRIGHTNESS.with(|slot| {
            if let Some(refresh) = slot.borrow().as_ref() {
                refresh();
            }
        });
    });
}

/// The floating terminal panels (wayland.nix's tui-panel): audio, network or bluetooth.
pub fn panel(which: &str) {
    crate::spawn_detached(&["tui-panel", which]);
}
