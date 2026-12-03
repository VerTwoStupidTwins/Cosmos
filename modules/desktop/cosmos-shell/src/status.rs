//! The right island's readings: volume (wpctl), screen brightness and battery (sysfs), and Bluetooth
//! (bluetoothctl). Polled on a thread: the sysfs files and wpctl every second, Bluetooth every five.
//! Changes go through swayosd-client, which shows its OSD as well.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread;
use std::time::Duration;

use relm4::Sender;

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Status {
    /// 0-100 (can go past with boosting), or None without a sink.
    pub volume: Option<u32>,
    pub muted: bool,
    /// 0-100, or None without a backlight (brigid).
    pub brightness: Option<u32>,
    pub battery: Option<Battery>,
    pub bluetooth: Bluetooth,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Battery {
    pub percent: u32,
    pub charging: bool,
    pub full: bool,
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub enum Bluetooth {
    /// No adapter, or bluetoothd isn't answering.
    #[default]
    Missing,
    Off,
    On,
    Connected,
}

pub fn follow<M: Send + 'static>(tx: Sender<M>, wrap: fn(Status) -> M) {
    thread::spawn(move || {
        let mut last = None;
        let mut bluetooth = Bluetooth::Missing;
        let mut tick = 0u64;
        loop {
            if tick.is_multiple_of(5) {
                bluetooth = read_bluetooth();
            }
            let (volume, muted) = read_volume();
            let now = Status {
                volume,
                muted,
                brightness: read_brightness(),
                battery: read_battery(),
                bluetooth,
            };
            if last.as_ref() != Some(&now) {
                tx.emit(wrap(now.clone()));
                last = Some(now);
            }
            thread::sleep(Duration::from_secs(1));
            tick += 1;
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
    let text = String::from_utf8_lossy(&out.stdout);
    let volume = text
        .split_whitespace()
        .nth(1)
        .and_then(|v| v.parse::<f64>().ok())
        .map(|v| (v * 100.0).round() as u32);
    (volume, text.contains("[MUTED]"))
}

fn read_number(path: &Path) -> Option<u64> {
    fs::read_to_string(path).ok()?.trim().parse().ok()
}

fn first_in(class: &str, keep: impl Fn(&Path) -> bool) -> Option<PathBuf> {
    fs::read_dir(Path::new("/sys/class").join(class))
        .ok()?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .find(|p| keep(p))
}

fn read_brightness() -> Option<u32> {
    let dir = first_in("backlight", |_| true)?;
    let now = read_number(&dir.join("brightness"))?;
    let max = read_number(&dir.join("max_brightness"))?.max(1);
    Some((now * 100 / max) as u32)
}

/// The laptop's own battery: a power_supply of type Battery with scope System (pens and mice say Device).
fn read_battery() -> Option<Battery> {
    let dir = first_in("power_supply", |p| {
        let read = |f: &str| fs::read_to_string(p.join(f)).unwrap_or_default();
        read("type").trim() == "Battery" && read("scope").trim() != "Device"
    })?;
    let percent = read_number(&dir.join("capacity"))? as u32;
    let status = fs::read_to_string(dir.join("status")).unwrap_or_default();
    Some(Battery {
        percent,
        charging: status.trim() == "Charging",
        full: status.trim() == "Full" || status.trim() == "Not charging",
    })
}

fn read_bluetooth() -> Bluetooth {
    let run = |args: &[&str]| {
        Command::new("bluetoothctl")
            .args(args)
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
    };
    match run(&["show"]) {
        None => Bluetooth::Missing,
        Some(show) if !show.contains("Controller") => Bluetooth::Missing,
        Some(show) if !show.contains("Powered: yes") => Bluetooth::Off,
        Some(_) => match run(&["devices", "Connected"]) {
            Some(d) if d.lines().any(|l| l.starts_with("Device ")) => Bluetooth::Connected,
            _ => Bluetooth::On,
        },
    }
}

/// Runs `cmd` without waiting on it (tui-panel lives as long as its terminal); a thread reaps it.
fn spawn(cmd: &str, args: &[&str]) {
    match Command::new(cmd).args(args).spawn() {
        Ok(mut child) => {
            thread::spawn(move || child.wait());
        }
        Err(e) => eprintln!("couldn't run {cmd}: {e}"),
    }
}

pub fn volume_step(up: bool) {
    let step = if up { "+5" } else { "-5" };
    spawn("swayosd-client", &["--max-volume", "100", "--output-volume", step]);
}

pub fn toggle_mute() {
    spawn("swayosd-client", &["--output-volume", "mute-toggle"]);
}

pub fn brightness_step(up: bool) {
    spawn("swayosd-client", &["--brightness", if up { "+5" } else { "-5" }]);
}

/// The floating terminal panels (wayland.nix's tui-panel): audio, network or bluetooth.
pub fn panel(which: &str) {
    spawn("tui-panel", &[which]);
}

/// The power menu is still Quickshell's.
pub fn power_menu() {
    spawn("qs", &["-c", "bar", "ipc", "call", "power", "toggle"]);
}
