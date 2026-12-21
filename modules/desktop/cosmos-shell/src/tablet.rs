//! 2-in-1 convertible tablet mode and touch edge swipes:
//! - Watches `/dev/input/tablet-mode` (`SW_TABLET_MODE`) via `evtest` on convertible hosts (`COSMOS_CONVERTIBLE=1`).
//! - While folded: runs `iio-niri` on `eDP-1` (unless rotation is locked), runs `wvkbd-mobintl` themed from the active
//!   wallpaper's Material 3 palette, and shows 4 thin touch edge-swipe strips along `eDP-1`:
//!   - top: open swaync notification center
//!   - bottom: toggle on-screen keyboard
//!   - left / right: previous / next workspace (right strip hides while the Pen Menu is open)
//! - Unfolding back to laptop mode stops `iio-niri` and `wvkbd-mobintl`, clears rotation lock, and resets `eDP-1`
//!   transform to normal. Completely inert on non-convertible hosts.

use std::cell::Cell;
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::rc::Rc;
use std::thread;
use std::time::Duration;

use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::Sender;
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, glib};

pub const BUILTIN_OUTPUT: &str = "eDP-1";
const DEVICE: &str = "/dev/input/tablet-mode";
const SWIPE_DISTANCE: f64 = 70.0;

#[derive(Debug, Clone, Copy)]
pub enum TabletAction {
    Toggle,
    RotationLock,
    Keyboard,
}

#[derive(Debug, Clone, Copy)]
enum EdgeSide {
    Top,
    Bottom,
    Left,
    Right,
}

struct EdgeStrip {
    side: EdgeSide,
    window: gtk::Window,
}

pub struct TabletManager {
    available: bool,
    active: bool,
    rotation_locked: bool,
    pen_menu_open: bool,
    rotator: Option<Child>,
    keyboard: Option<Child>,
    edges: Vec<EdgeStrip>,
}

impl TabletManager {
    pub fn new<M: Send + 'static>(tx: Sender<M>, on_action: fn(TabletAction) -> M) -> Self {
        let available = is_convertible();
        let edges = if available {
            build_edge_strips(tx, on_action)
        } else {
            Vec::new()
        };
        TabletManager {
            available,
            active: false,
            rotation_locked: false,
            pen_menu_open: false,
            rotator: None,
            keyboard: None,
            edges,
        }
    }

    pub fn is_active(&self) -> bool {
        self.active
    }

    pub fn is_rotation_locked(&self) -> bool {
        self.rotation_locked
    }

    /// Starts the `evtest` switch watcher on convertible hardware.
    pub fn follow<M: Send + 'static>(tx: Sender<M>, wrap: fn(bool) -> M) {
        if !is_convertible() {
            return;
        }
        thread::spawn(move || {
            loop {
                if let Ok(status) = Command::new("evtest")
                    .args(["--query", DEVICE, "EV_SW", "SW_TABLET_MODE"])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                {
                    tx.emit(wrap(status.code() == Some(10)));
                }

                if let Ok(mut child) = Command::new("evtest")
                    .arg(DEVICE)
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .spawn()
                {
                    if let Some(stdout) = child.stdout.take() {
                        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                            if line.contains("(SW_TABLET_MODE), value 1") {
                                tx.emit(wrap(true));
                            } else if line.contains("(SW_TABLET_MODE), value 0") {
                                tx.emit(wrap(false));
                            }
                        }
                    }
                    let _ = child.wait();
                }
                thread::sleep(Duration::from_secs(5));
            }
        });
    }

    pub fn set_active(&mut self, active: bool) -> bool {
        if !self.available || self.active == active {
            return false;
        }
        self.active = active;
        if !active {
            self.rotation_locked = false;
            crate::spawn_detached(&[
                "niri",
                "msg",
                "output",
                BUILTIN_OUTPUT,
                "transform",
                "normal",
            ]);
        }
        self.sync();
        true
    }

    pub fn handle(&mut self, action: TabletAction) -> bool {
        match action {
            TabletAction::Toggle => self.set_active(!self.active),
            TabletAction::RotationLock => {
                if !self.available {
                    return false;
                }
                self.rotation_locked = !self.rotation_locked;
                self.sync();
                true
            }
            TabletAction::Keyboard => {
                self.toggle_keyboard();
                false
            }
        }
    }

    pub fn set_pen_menu_open(&mut self, open: bool) {
        if self.pen_menu_open != open {
            self.pen_menu_open = open;
            self.sync_edges();
        }
    }

    /// Restarts `wvkbd-mobintl` when the wallpaper theme changes (it only reads colours at launch).
    pub fn on_theme_changed(&mut self) {
        if self.keyboard.is_some() {
            stop_child(&mut self.keyboard);
            if self.active {
                self.keyboard = spawn_wvkbd();
            }
        }
    }

    fn toggle_keyboard(&mut self) {
        if let Some(child) = &mut self.keyboard {
            if matches!(child.try_wait(), Ok(Some(_))) {
                self.keyboard = spawn_wvkbd();
                return;
            }
            // wvkbd toggles visibility on SIGRTMIN (34 on glibc Linux).
            let pid = child.id().to_string();
            crate::spawn_detached(&["kill", "-34", &pid]);
        }
    }

    fn sync(&mut self) {
        let want_rotator = self.active && !self.rotation_locked;
        if want_rotator && !is_running(&mut self.rotator) {
            self.rotator = Command::new("iio-niri")
                .args(["listen", "--monitor", BUILTIN_OUTPUT])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .ok();
        } else if !want_rotator {
            stop_child(&mut self.rotator);
        }

        if self.active && !is_running(&mut self.keyboard) {
            self.keyboard = spawn_wvkbd();
        } else if !self.active {
            stop_child(&mut self.keyboard);
        }

        self.sync_edges();
    }

    fn sync_edges(&self) {
        for edge in &self.edges {
            let show = self.active && !(matches!(edge.side, EdgeSide::Right) && self.pen_menu_open);
            if edge.window.is_visible() != show {
                edge.window.set_visible(show);
            }
        }
    }
}

impl Drop for TabletManager {
    fn drop(&mut self) {
        stop_child(&mut self.rotator);
        stop_child(&mut self.keyboard);
    }
}

pub fn is_convertible() -> bool {
    std::env::var("COSMOS_CONVERTIBLE").ok().as_deref() == Some("1") || Path::new(DEVICE).exists()
}

fn is_running(slot: &mut Option<Child>) -> bool {
    match slot {
        Some(child) => match child.try_wait() {
            Ok(None) => true,
            _ => {
                *slot = None;
                false
            }
        },
        None => false,
    }
}

fn stop_child(slot: &mut Option<Child>) {
    if let Some(mut child) = slot.take() {
        let _ = child.kill();
        let _ = child.wait();
    }
}

fn spawn_wvkbd() -> Option<Child> {
    let font = std::env::var("COSMOS_SANS_FONT")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "Plus Jakarta Sans".into());
    let font_arg = format!("{font} 16");
    let c = read_wvkbd_colors();
    Command::new("wvkbd-mobintl")
        .args([
            "--auto",
            "--hidden",
            "--fn",
            &font_arg,
            "--bg",
            &c.surface,
            "--fg",
            &c.surface_high,
            "--fg-sp",
            &c.surface_low,
            "--press",
            &c.primary,
            "--press-sp",
            &c.primary,
            "--swipe",
            &c.primary,
            "--swipe-sp",
            &c.primary,
            "--text",
            &c.on_surface,
            "--text-sp",
            &c.primary,
            "--text-press",
            &c.on_primary,
            "--text-press-sp",
            &c.on_primary,
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .ok()
}

struct WvkbdColors {
    surface: String,
    surface_low: String,
    surface_high: String,
    primary: String,
    on_surface: String,
    on_primary: String,
}

fn read_wvkbd_colors() -> WvkbdColors {
    let mut out = WvkbdColors {
        surface: "141218".into(),
        surface_low: "1d1b20".into(),
        surface_high: "2b2930".into(),
        primary: "d0bcff".into(),
        on_surface: "e6e0e9".into(),
        on_primary: "381e72".into(),
    };
    let path = glib::user_state_dir().join("theme/palette.json");
    let Ok(text) = fs::read_to_string(path) else {
        return out;
    };
    let Ok(val) = serde_json::from_str::<serde_json::Value>(&text) else {
        return out;
    };
    let role = |name: &str| -> Option<String> {
        val["colors"][name]["dark"]["color"]
            .as_str()
            .map(|s| s.trim_start_matches('#').to_owned())
            .filter(|s| s.len() == 6)
    };
    if let Some(s) = role("surface") {
        out.surface = s;
    }
    if let Some(s) = role("surface_container_low") {
        out.surface_low = s;
    }
    if let Some(s) = role("surface_container_high") {
        out.surface_high = s;
    }
    if let Some(s) = role("primary") {
        out.primary = s;
    }
    if let Some(s) = role("on_surface") {
        out.on_surface = s;
    }
    if let Some(s) = role("on_primary") {
        out.on_primary = s;
    }
    out
}

fn builtin_monitor() -> Option<gdk::Monitor> {
    let display = gdk::Display::default()?;
    let list = display.monitors();
    let mut first = None;
    for i in 0..list.n_items() {
        if let Some(mon) = list.item(i).and_downcast::<gdk::Monitor>() {
            if first.is_none() {
                first = Some(mon.clone());
            }
            if mon.connector().as_deref() == Some(BUILTIN_OUTPUT) {
                return Some(mon);
            }
        }
    }
    first
}

fn build_edge_strips<M: Send + 'static>(
    tx: Sender<M>,
    on_action: fn(TabletAction) -> M,
) -> Vec<EdgeStrip> {
    let monitor = builtin_monitor();
    [
        EdgeSide::Top,
        EdgeSide::Bottom,
        EdgeSide::Left,
        EdgeSide::Right,
    ]
    .into_iter()
    .map(|side| {
        let window = gtk::Window::builder().css_classes(["cosmos-edge"]).build();
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-edge"));
        window.set_layer(Layer::Overlay);
        window.set_exclusive_zone(-1);
        window.set_keyboard_mode(KeyboardMode::None);
        if let Some(mon) = &monitor {
            window.set_monitor(Some(mon));
        }

        let vertical = matches!(side, EdgeSide::Top | EdgeSide::Bottom);
        window.set_anchor(Edge::Top, !matches!(side, EdgeSide::Bottom));
        window.set_anchor(Edge::Bottom, !matches!(side, EdgeSide::Top));
        window.set_anchor(Edge::Left, !matches!(side, EdgeSide::Right));
        window.set_anchor(Edge::Right, !matches!(side, EdgeSide::Left));

        let fill = gtk::Box::builder()
            .css_classes(["edge-fill"])
            .hexpand(true)
            .vexpand(true)
            .opacity(0.0)
            .build();
        if vertical {
            fill.set_height_request(6);
        } else {
            fill.set_width_request(10);
        }
        window.set_child(Some(&fill));

        let drag = gtk::GestureDrag::new();
        let fired = Rc::new(Cell::new(false));
        let fill_begin = fill.clone();
        let fired_begin = fired.clone();
        drag.connect_drag_begin(move |_, _, _| {
            fired_begin.set(false);
            fill_begin.set_opacity(0.0);
        });

        let fill_upd = fill.clone();
        let fired_upd = fired.clone();
        let tx_upd = tx.clone();
        drag.connect_drag_update(move |_, dx, dy| {
            if fired_upd.get() {
                return;
            }
            let inward = match side {
                EdgeSide::Top => dy,
                EdgeSide::Bottom => -dy,
                EdgeSide::Left => dx,
                EdgeSide::Right => -dx,
            };
            let progress = (inward / SWIPE_DISTANCE).clamp(0.0, 1.0);
            fill_upd.set_opacity(progress * 0.9);
            if progress >= 1.0 {
                fired_upd.set(true);
                match side {
                    EdgeSide::Top => {
                        crate::spawn_detached(&["swaync-client", "--open-panel", "--skip-wait"]);
                    }
                    EdgeSide::Bottom => tx_upd.emit(on_action(TabletAction::Keyboard)),
                    EdgeSide::Left => crate::niri::focus_workspace_delta(true),
                    EdgeSide::Right => crate::niri::focus_workspace_delta(false),
                }
            }
        });

        let fill_end = fill.clone();
        drag.connect_drag_end(move |_, _, _| fill_end.set_opacity(0.0));
        window.add_controller(drag);

        EdgeStrip { side, window }
    })
    .collect()
}
