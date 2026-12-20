//! The right island's readings:
//! - Volume: PipeWire/WirePlumber via `pactl subscribe` + `wpctl get-volume` (falls back to 2 s polling without pactl).
//! - Brightness: sysfs `/sys/class/backlight` watched with `gio::FileMonitor` (+ immediate refresh after scroll and a
//!   lightweight 5 s sysfs fallback when a backlight exists; idle on desktops without one).
//! - Network: NetworkManager over D-Bus (`gio::DBusProxy`, including active AP signal strength).
//! - Battery & Pen: UPower over D-Bus (`DisplayDevice` and pen devices).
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
    pub network: Network,
    pub battery: Option<Battery>,
    pub pen: Option<u32>,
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
            StatusUpdate::Network(network) => self.network = network,
            StatusUpdate::Battery(battery) => self.battery = battery,
            StatusUpdate::Pen(pen) => self.pen = pen,
            StatusUpdate::Bluetooth(bluetooth) => self.bluetooth = bluetooth,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StatusUpdate {
    Volume { volume: Option<u32>, muted: bool },
    Brightness(Option<u32>),
    Network(Network),
    Battery(Option<Battery>),
    Pen(Option<u32>),
    Bluetooth(Bluetooth),
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Network {
    /// NetworkManager isn't answering.
    #[default]
    Missing,
    Disconnected,
    Wired {
        name: String,
    },
    Wifi {
        ssid: String,
        strength: u8,
    },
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
    static REFRESH_NETWORK: RefCell<Option<Rc<dyn Fn()>>> = const { RefCell::new(None) };
    static REFRESH_PEN: RefCell<Option<Rc<dyn Fn()>>> = const { RefCell::new(None) };
}

pub fn follow<M: Send + 'static>(tx: Sender<M>, wrap: fn(StatusUpdate) -> M) {
    watch_volume(tx.clone(), wrap);
    watch_brightness(tx.clone(), wrap);
    watch_network(tx.clone(), wrap);
    watch_battery(tx.clone(), wrap);
    watch_pen(tx.clone(), wrap);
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

// ---- Network (NetworkManager over D-Bus) ---------------------------------------------------------------------

fn watch_network<M: Send + 'static>(tx: Sender<M>, wrap: fn(StatusUpdate) -> M) {
    glib::spawn_future_local(async move {
        let nm = match gio::DBusProxy::for_bus_future(
            gio::BusType::System,
            gio::DBusProxyFlags::NONE,
            None,
            "org.freedesktop.NetworkManager",
            "/org/freedesktop/NetworkManager",
            "org.freedesktop.NetworkManager",
        )
        .await
        {
            Ok(p) => p,
            Err(e) => {
                eprintln!("NetworkManager D-Bus proxy: {e}");
                return;
            }
        };

        let last: Arc<Mutex<Option<Network>>> = Arc::new(Mutex::new(None));
        let ap_holder: Rc<RefCell<Option<gio::DBusProxy>>> = Rc::new(RefCell::new(None));
        let emit_net: Arc<dyn Fn(Network) + Send + Sync> = Arc::new({
            let last = last.clone();
            move |now: Network| {
                let mut guard = last.lock().unwrap();
                if *guard != Some(now.clone()) {
                    *guard = Some(now.clone());
                    drop(guard);
                    tx.emit(wrap(StatusUpdate::Network(now)));
                }
            }
        });

        let trigger: Rc<dyn Fn()> = {
            let nm = nm.clone();
            let ap_holder = ap_holder.clone();
            let emit_net = emit_net.clone();
            Rc::new(move || {
                let nm = nm.clone();
                let ap_holder = ap_holder.clone();
                let emit_net = emit_net.clone();
                glib::spawn_future_local(async move {
                    refresh_network(&nm, &ap_holder, &emit_net).await;
                });
            })
        };

        trigger();
        REFRESH_NETWORK.with(|slot| *slot.borrow_mut() = Some(trigger.clone()));

        nm.connect_g_properties_changed(|_, _, _| {
            glib::idle_add_once(|| {
                REFRESH_NETWORK.with(|slot| {
                    if let Some(f) = slot.borrow().as_ref() {
                        f();
                    }
                });
            });
        });
        nm.connect_notify_local(Some("g-name-owner"), move |_, _| {
            trigger();
        });
        std::mem::forget(nm);
    });
}

async fn refresh_network(
    nm: &gio::DBusProxy,
    ap_holder: &Rc<RefCell<Option<gio::DBusProxy>>>,
    emit: &Arc<dyn Fn(Network) + Send + Sync>,
) {
    if nm.name_owner().is_none() {
        *ap_holder.borrow_mut() = None;
        emit(Network::Missing);
        return;
    }

    let paths: Vec<String> = nm
        .cached_property("ActiveConnections")
        .map(|v| {
            v.iter()
                .filter_map(|c| c.str().map(str::to_owned))
                .collect()
        })
        .unwrap_or_default();

    let mut wired: Option<String> = None;
    let mut wifi: Option<(String, String)> = None;
    let mut fallback: Option<String> = None;

    for path in paths {
        let Ok(active) = gio::DBusProxy::for_bus_future(
            gio::BusType::System,
            gio::DBusProxyFlags::DO_NOT_CONNECT_SIGNALS,
            None,
            "org.freedesktop.NetworkManager",
            &path,
            "org.freedesktop.NetworkManager.Connection.Active",
        )
        .await
        else {
            continue;
        };

        // NM_ACTIVE_CONNECTION_STATE_ACTIVATED = 2.
        let state = active
            .cached_property("State")
            .and_then(|v| v.get::<u32>())
            .unwrap_or(0);
        if state != 2 {
            continue;
        }
        let kind = active
            .cached_property("Type")
            .and_then(|v| v.get::<String>())
            .unwrap_or_default();
        let id = active
            .cached_property("Id")
            .and_then(|v| v.get::<String>())
            .unwrap_or_default();

        match kind.as_str() {
            "802-3-ethernet" => {
                wired = Some(if id.is_empty() { "Wired".into() } else { id });
                break;
            }
            "802-11-wireless" if wifi.is_none() => {
                let ap_path = active
                    .cached_property("SpecificObject")
                    .and_then(|v| v.str().map(str::to_owned))
                    .unwrap_or_default();
                wifi = Some((id, ap_path));
            }
            // Skip VPNs / tunnels (NetBird wt0, WireGuard) and loopback so they don't shadow Wi-Fi/Ethernet.
            "vpn" | "wireguard" | "tun" | "loopback" => {}
            _ if fallback.is_none() => {
                fallback = Some(if id.is_empty() { kind } else { id });
            }
            _ => {}
        }
    }

    if let Some(name) = wired {
        *ap_holder.borrow_mut() = None;
        emit(Network::Wired { name });
        return;
    }

    if let Some((id, ap_path)) = wifi {
        if !ap_path.is_empty()
            && ap_path != "/"
            && let Ok(ap) = gio::DBusProxy::for_bus_future(
                gio::BusType::System,
                gio::DBusProxyFlags::NONE,
                None,
                "org.freedesktop.NetworkManager",
                &ap_path,
                "org.freedesktop.NetworkManager.AccessPoint",
            )
            .await
        {
            let read_ap = {
                let fallback_id = id.clone();
                move |p: &gio::DBusProxy| -> Network {
                    let strength = p
                        .cached_property("Strength")
                        .and_then(|v| v.get::<u8>())
                        .unwrap_or(0);
                    let ssid = p
                        .cached_property("Ssid")
                        .and_then(|v| v.get::<Vec<u8>>())
                        .and_then(|b| String::from_utf8(b).ok())
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| fallback_id.clone());
                    Network::Wifi { ssid, strength }
                }
            };
            emit(read_ap(&ap));
            let emit_ap = emit.clone();
            ap.connect_g_properties_changed(move |p, _, _| emit_ap(read_ap(p)));
            *ap_holder.borrow_mut() = Some(ap);
            return;
        }
        *ap_holder.borrow_mut() = None;
        emit(Network::Wifi {
            ssid: id,
            strength: 100,
        });
        return;
    }

    *ap_holder.borrow_mut() = None;
    match fallback {
        Some(name) => emit(Network::Wired { name }),
        None => emit(Network::Disconnected),
    }
}

// ---- Pen battery (UPower pen device over D-Bus, for 2-in-1s like tenjin) -------------------------------------

fn watch_pen<M: Send + 'static>(tx: Sender<M>, wrap: fn(StatusUpdate) -> M) {
    glib::spawn_future_local(async move {
        let upower = match gio::DBusProxy::for_bus_future(
            gio::BusType::System,
            gio::DBusProxyFlags::NONE,
            None,
            "org.freedesktop.UPower",
            "/org/freedesktop/UPower",
            "org.freedesktop.UPower",
        )
        .await
        {
            Ok(p) => p,
            Err(_) => return,
        };

        let last: Arc<Mutex<Option<Option<u32>>>> = Arc::new(Mutex::new(None));
        let pen_holder: Rc<RefCell<Option<gio::DBusProxy>>> = Rc::new(RefCell::new(None));
        let emit_pen: Arc<dyn Fn(Option<u32>) + Send + Sync> = Arc::new({
            let last = last.clone();
            move |now: Option<u32>| {
                let mut guard = last.lock().unwrap();
                if *guard != Some(now) {
                    *guard = Some(now);
                    drop(guard);
                    tx.emit(wrap(StatusUpdate::Pen(now)));
                }
            }
        });

        let refresh: Rc<dyn Fn()> = {
            let upower = upower.clone();
            let pen_holder = pen_holder.clone();
            let emit_pen = emit_pen.clone();
            Rc::new(move || {
                let upower = upower.clone();
                let pen_holder = pen_holder.clone();
                let emit_pen = emit_pen.clone();
                glib::spawn_future_local(async move {
                    refresh_pen(&upower, &pen_holder, &emit_pen).await;
                });
            })
        };

        refresh();
        REFRESH_PEN.with(|slot| *slot.borrow_mut() = Some(refresh.clone()));

        upower.connect_g_signal(None, |_, _, signal, _| {
            if signal == "DeviceAdded" || signal == "DeviceRemoved" {
                glib::idle_add_once(|| {
                    REFRESH_PEN.with(|slot| {
                        if let Some(f) = slot.borrow().as_ref() {
                            f();
                        }
                    });
                });
            }
        });
        upower.connect_notify_local(Some("g-name-owner"), move |_, _| {
            refresh();
        });
        std::mem::forget(upower);
    });
}

async fn refresh_pen(
    upower: &gio::DBusProxy,
    pen_holder: &Rc<RefCell<Option<gio::DBusProxy>>>,
    emit: &Arc<dyn Fn(Option<u32>) + Send + Sync>,
) {
    let Ok(reply) = upower
        .call_future("EnumerateDevices", None, gio::DBusCallFlags::NONE, 2000)
        .await
    else {
        *pen_holder.borrow_mut() = None;
        emit(None);
        return;
    };

    let paths: Vec<String> = reply
        .child_value(0)
        .iter()
        .filter_map(|c| c.str().map(str::to_owned))
        .collect();

    for path in paths {
        let Ok(dev) = gio::DBusProxy::for_bus_future(
            gio::BusType::System,
            gio::DBusProxyFlags::NONE,
            None,
            "org.freedesktop.UPower",
            &path,
            "org.freedesktop.UPower.Device",
        )
        .await
        else {
            continue;
        };

        // UP_DEVICE_KIND_PEN = 11.
        let kind = dev
            .cached_property("Type")
            .and_then(|v| v.get::<u32>())
            .unwrap_or(0);
        if kind != 11 {
            continue;
        }
        let read_pct = |p: &gio::DBusProxy| -> Option<u32> {
            let present = p
                .cached_property("IsPresent")
                .and_then(|v| v.get::<bool>())
                .unwrap_or(false);
            if !present {
                return None;
            }
            p.cached_property("Percentage")
                .and_then(|v| v.get::<f64>())
                .map(|pct| pct.round().clamp(0.0, 100.0) as u32)
        };
        emit(read_pct(&dev));
        let emit_dev = emit.clone();
        dev.connect_g_properties_changed(move |p, _, _| emit_dev(read_pct(p)));
        *pen_holder.borrow_mut() = Some(dev);
        return;
    }

    *pen_holder.borrow_mut() = None;
    emit(None);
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
