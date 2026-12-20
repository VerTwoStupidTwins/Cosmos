//! cosmos-shell: the desktop's bar, in Rust (GTK4 + relm4 + gtk4-layer-shell), on its way to replacing the
//! Quickshell one piece by piece. For now a top bar on the first screen: niri's workspaces and the focused window's
//! title, the clock, the status island and swaync's notification count; and the power menu (`cosmos-shell power`).
//!
//! Styling is CSS, reloaded whenever its files change, so looks can be tuned without a rebuild:
//! - style.css, built in, or the file named by $COSMOS_SHELL_STYLE (point it at the repo copy while working on it);
//! - $XDG_STATE_HOME/theme/cosmos-shell.css, the wallpaper's colours as Material 3 role names (theme.nix);
//! - $XDG_CONFIG_HOME/cosmos-shell/style.css, if it exists, for local overrides.
//!
//! Pass `--dev` (or set $COSMOS_SHELL_DEV) to run a non-unique instance alongside the running systemd bar.

mod niri;
mod notifications;
mod power;
mod status;
mod style;

use std::collections::HashMap;
use std::time::Duration;

use gtk4_layer_shell::{Edge, Layer, LayerShell};
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, gio, glib};
use relm4::{Component, ComponentController, ComponentParts, ComponentSender, Controller, RelmApp};

use crate::niri::NiriView;
use crate::power::{PowerMenu, PowerMsg};
use crate::status::{Bluetooth, Status, StatusUpdate};

#[derive(Debug)]
enum Msg {
    Niri(NiriView),
    Notifications { count: u32, dnd: bool },
    Status(StatusUpdate),
    Tick,
    MonitorsChanged,
    PowerMenu,
}

struct Bar {
    /// The monitor this bar is pinned to, and its connector name (eDP-1) for picking workspaces.
    monitor: Option<gdk::Monitor>,
    output: Option<String>,
    niri: NiriView,
    date: String,
    time: String,
    count: u32,
    dnd: bool,
    status: Status,
    power: Controller<PowerMenu>,
}

struct Widgets {
    start: gtk::Box,
    workspaces: gtk::Box,
    /// Persistent workspace buttons keyed by niri workspace id so CSS transitions animate in place.
    ws_buttons: HashMap<u64, gtk::Button>,
    ws_order: Vec<u64>,
    title: gtk::Label,
    clock_date: gtk::Label,
    clock_time: gtk::Label,
    notifications: gtk::Button,
    bell: gtk::Label,
    count: gtk::Label,
    controls: gtk::Box,
    volume: gtk::Button,
    volume_icon: gtk::Label,
    brightness: gtk::Button,
    bluetooth: gtk::Button,
    bluetooth_icon: gtk::Label,
    battery: gtk::Box,
    battery_icon: gtk::Label,
    battery_label: gtk::Label,
}

impl Component for Bar {
    type CommandOutput = ();
    type Input = Msg;
    type Output = ();
    type Init = ();
    type Root = gtk::Window;
    type Widgets = Widgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder().css_classes(["cosmos-bar"]).build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        let display = gdk::Display::default();
        let monitor = display
            .as_ref()
            .and_then(|d| d.monitors().item(0))
            .and_downcast::<gdk::Monitor>();

        window.init_layer_shell();
        window.set_namespace(Some("cosmos-shell"));
        window.set_layer(Layer::Top);
        for edge in [Edge::Top, Edge::Left, Edge::Right] {
            window.set_anchor(edge, true);
        }
        window.auto_exclusive_zone_enable();
        if let Some(monitor) = &monitor {
            window.set_monitor(Some(monitor));
        }

        if let Some(display) = &display {
            let monitors = display.monitors();
            let s = sender.input_sender().clone();
            monitors.connect_items_changed(move |_, _, _, _| s.emit(Msg::MonitorsChanged));
            // Keep the ListModel alive so the signal keeps firing on monitor hotplug.
            std::mem::forget(monitors);
        }

        // [ workspaces · title ]      [ clock ]      [ controls · battery · notifications · power ]
        let bar = gtk::CenterBox::builder().css_classes(["bar"]).build();

        let start = gtk::Box::builder()
            .spacing(12)
            .css_classes(["start"])
            .build();
        let workspaces = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .css_classes(["workspaces"])
            .build();
        let title = gtk::Label::builder()
            .css_classes(["title"])
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .max_width_chars(60)
            .visible(false)
            .build();
        start.append(&workspaces);
        start.append(&title);

        let clock = gtk::Box::builder()
            .spacing(8)
            .valign(gtk::Align::Center)
            .css_classes(["clock"])
            .build();
        let clock_date = gtk::Label::builder().css_classes(["clock-date"]).build();
        let clock_time = gtk::Label::builder().css_classes(["clock-time"]).build();
        clock.append(&clock_date);
        clock.append(&clock_time);

        // The right island: connected controls group, battery pill, notifications badge, and power button.
        let end = gtk::Box::builder().spacing(6).css_classes(["end"]).build();

        let controls = gtk::Box::builder()
            .spacing(2)
            .css_classes(["controls"])
            .visible(false)
            .build();

        let (volume, volume_icon) = ctrl_button("volume_up", &["ctrl"]);
        volume.set_visible(false);
        volume.connect_clicked(|_| status::panel("audio"));
        on_right_click(&volume, status::toggle_mute);
        on_scroll(&volume, status::volume_step);

        let (brightness, _) = ctrl_button("light_mode", &["ctrl"]);
        brightness.set_visible(false);
        on_scroll(&brightness, status::brightness_step);

        let (bluetooth, bluetooth_icon) = ctrl_button("bluetooth", &["ctrl"]);
        bluetooth.set_visible(false);
        bluetooth.connect_clicked(|_| status::panel("bluetooth"));

        controls.append(&volume);
        controls.append(&brightness);
        controls.append(&bluetooth);

        let battery = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .css_classes(["pill", "battery"])
            .visible(false)
            .build();
        let battery_icon = symbol("battery_full");
        let battery_label = gtk::Label::new(None);
        battery.append(&battery_icon);
        battery.append(&battery_label);

        let notifications = gtk::Button::builder()
            .css_classes(["pill", "notifications"])
            .build();
        let chip_box = gtk::Box::builder()
            .spacing(5)
            .valign(gtk::Align::Center)
            .build();
        let bell = symbol("notifications");
        let count = gtk::Label::builder().visible(false).build();
        chip_box.append(&bell);
        chip_box.append(&count);
        notifications.set_child(Some(&chip_box));
        notifications.connect_clicked(|_| notifications::toggle_panel());
        on_right_click(&notifications, notifications::toggle_dnd);

        let (power, _) = ctrl_button("power_settings_new", &["power-btn"]);
        power.set_tooltip_text(Some("Power"));
        let s = sender.clone();
        power.connect_clicked(move |_| s.input(Msg::PowerMenu));

        end.append(&controls);
        end.append(&battery);
        end.append(&notifications);
        end.append(&power);

        bar.set_start_widget(Some(&start));
        bar.set_center_widget(Some(&clock));
        bar.set_end_widget(Some(&end));
        window.set_child(Some(&bar));

        style::load();

        niri::follow(sender.input_sender().clone(), Msg::Niri);
        notifications::follow(sender.input_sender().clone(), |count, dnd| {
            Msg::Notifications { count, dnd }
        });
        status::follow(sender.input_sender().clone(), Msg::Status);
        let tick = sender.input_sender().clone();
        glib::timeout_add_local(Duration::from_secs(1), move || {
            tick.emit(Msg::Tick);
            glib::ControlFlow::Continue
        });

        // `cosmos-shell power` (a keybind) reaches the running bar through this action.
        let action = gio::SimpleAction::new(POWER_ACTION, None);
        let s = sender.input_sender().clone();
        action.connect_activate(move |_, _| s.emit(Msg::PowerMenu));
        relm4::main_application().add_action(&action);

        let output = monitor
            .as_ref()
            .and_then(|m| m.connector())
            .map(|c| c.to_string());
        let mut model = Bar {
            monitor,
            output,
            niri: NiriView::default(),
            date: String::new(),
            time: String::new(),
            count: 0,
            dnd: false,
            status: Status::default(),
            power: PowerMenu::builder().launch(()).detach(),
        };
        let widgets = Widgets {
            start,
            workspaces,
            ws_buttons: HashMap::new(),
            ws_order: Vec::new(),
            title,
            clock_date,
            clock_time,
            notifications,
            bell,
            count,
            controls,
            volume,
            volume_icon,
            brightness,
            bluetooth,
            bluetooth_icon,
            battery,
            battery_icon,
            battery_label,
        };
        model.draw_clock(&widgets);
        window.present();
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        widgets: &mut Widgets,
        msg: Msg,
        _: ComponentSender<Self>,
        window: &Self::Root,
    ) {
        match msg {
            Msg::Niri(view) => {
                self.niri = view;
                self.draw_niri(widgets);
            }
            Msg::Notifications { count, dnd } => {
                (self.count, self.dnd) = (count, dnd);
                self.draw_notifications(widgets);
            }
            Msg::Status(update) => {
                self.status.apply(update);
                self.draw_status(widgets);
            }
            Msg::Tick => self.draw_clock(widgets),
            Msg::MonitorsChanged => {
                if self.sync_monitor(window) {
                    self.draw_niri(widgets);
                }
            }
            Msg::PowerMenu => self.power.emit(PowerMsg::Toggle),
        }
    }
}

impl Bar {
    /// Re-pins the bar if its monitor disappeared or none was present at startup.
    fn sync_monitor(&mut self, window: &gtk::Window) -> bool {
        let Some(display) = gdk::Display::default() else {
            return false;
        };
        let monitors = display.monitors();
        let still_present = self.monitor.as_ref().is_some_and(|cur| {
            (0..monitors.n_items())
                .filter_map(|i| monitors.item(i).and_downcast::<gdk::Monitor>())
                .any(|m| &m == cur)
        });
        let next = if still_present {
            self.monitor.clone()
        } else {
            monitors.item(0).and_downcast::<gdk::Monitor>()
        };
        let next_output = next
            .as_ref()
            .and_then(|m| m.connector())
            .map(|c| c.to_string());
        if next == self.monitor && next_output == self.output {
            return false;
        }
        window.set_monitor(next.as_ref());
        self.monitor = next;
        self.output = next_output;
        true
    }

    fn draw_niri(&self, widgets: &mut Widgets) {
        let desired = self.niri.workspaces_on(self.output.as_deref());
        let desired_ids: Vec<u64> = desired.iter().map(|w| w.id).collect();

        if widgets.ws_order != desired_ids {
            widgets.ws_buttons.retain(|id, btn| {
                let keep = desired_ids.contains(id);
                if !keep {
                    widgets.workspaces.remove(btn);
                }
                keep
            });

            let mut prev: Option<gtk::Button> = None;
            for ws in &desired {
                let id = ws.id;
                let btn = widgets
                    .ws_buttons
                    .entry(id)
                    .or_insert_with(|| {
                        let pill = gtk::Button::builder()
                            .css_classes(["ws"])
                            .valign(gtk::Align::Center)
                            .build();
                        pill.connect_clicked(move |_| niri::focus_workspace(id));
                        widgets.workspaces.append(&pill);
                        pill
                    })
                    .clone();
                widgets.workspaces.reorder_child_after(&btn, prev.as_ref());
                prev = Some(btn);
            }
            widgets.ws_order = desired_ids;
        }

        for ws in desired {
            if let Some(pill) = widgets.ws_buttons.get(&ws.id) {
                set_class(pill, "focused", ws.focused);
                set_class(pill, "active", !ws.focused && ws.active);
                set_class(pill, "urgent", ws.urgent);
                set_class(pill, "occupied", ws.occupied);
                pill.set_tooltip_text(Some(&ws.label));
            }
        }

        let has_title = !self.niri.title.is_empty();
        widgets.title.set_label(&self.niri.title);
        widgets.title.set_visible(has_title);
        set_class(&widgets.start, "has-title", has_title);
    }

    fn draw_notifications(&self, widgets: &Widgets) {
        widgets.bell.set_label(if self.dnd {
            "notifications_off"
        } else {
            "notifications"
        });
        widgets.count.set_label(&self.count.to_string());
        widgets.count.set_visible(self.count > 0);
        set_class(
            &widgets.notifications,
            "has-unread",
            self.count > 0 && !self.dnd,
        );
        set_class(&widgets.notifications, "dnd", self.dnd);
    }

    fn draw_status(&self, w: &Widgets) {
        let s = &self.status;

        w.volume.set_visible(s.volume.is_some());
        if let Some(v) = s.volume {
            let icon = match (s.muted, v) {
                (true, _) => "volume_off",
                (_, 0) => "volume_mute",
                (_, ..=45) => "volume_down",
                _ => "volume_up",
            };
            w.volume_icon.set_label(icon);
            set_class(&w.volume, "muted", s.muted || v == 0);
            w.volume.set_tooltip_text(Some(&if s.muted {
                format!("Volume {v}% (muted)")
            } else {
                format!("Volume {v}%")
            }));
        }

        w.brightness.set_visible(s.brightness.is_some());
        if let Some(b) = s.brightness {
            w.brightness
                .set_tooltip_text(Some(&format!("Brightness {b}%")));
        }

        w.bluetooth.set_visible(s.bluetooth != Bluetooth::Missing);
        let (icon, tip) = match &s.bluetooth {
            Bluetooth::Off => ("bluetooth_disabled", "Bluetooth off".to_string()),
            Bluetooth::Connected(names) if names.len() == 1 => {
                ("bluetooth_connected", format!("Bluetooth · {}", names[0]))
            }
            Bluetooth::Connected(names) => (
                "bluetooth_connected",
                format!("Bluetooth · {}", names.join(", ")),
            ),
            _ => ("bluetooth", "Bluetooth on".to_string()),
        };
        w.bluetooth_icon.set_label(icon);
        w.bluetooth.set_tooltip_text(Some(&tip));
        set_class(
            &w.bluetooth,
            "on",
            matches!(s.bluetooth, Bluetooth::Connected(_)),
        );

        // Connected button group: round outer corners of whichever controls are visible on this host.
        let visible_controls: Vec<&gtk::Button> = [&w.volume, &w.brightness, &w.bluetooth]
            .into_iter()
            .filter(|b| b.is_visible())
            .collect();
        w.controls.set_visible(!visible_controls.is_empty());
        for (idx, btn) in visible_controls.iter().enumerate() {
            set_class(*btn, "first", idx == 0);
            set_class(*btn, "last", idx + 1 == visible_controls.len());
        }

        w.battery.set_visible(s.battery.is_some());
        if let Some(b) = &s.battery {
            let icon = if b.full {
                "battery_full"
            } else if b.charging {
                "battery_charging_full"
            } else {
                match b.percent {
                    0..=15 => "battery_alert",
                    16..=28 => "battery_1_bar",
                    29..=42 => "battery_2_bar",
                    43..=57 => "battery_3_bar",
                    58..=72 => "battery_4_bar",
                    73..=86 => "battery_5_bar",
                    87..=96 => "battery_6_bar",
                    _ => "battery_full",
                }
            };
            w.battery_icon.set_label(icon);
            w.battery_label.set_label(&format!("{}%", b.percent));
            let tip = match (
                b.full,
                b.charging,
                b.time_remaining.and_then(status::format_duration),
            ) {
                (true, _, _) => format!("Battery {}% · full", b.percent),
                (_, true, Some(d)) => format!("Charging · {}% · full in {d}", b.percent),
                (_, true, None) => format!("Charging · {}%", b.percent),
                (_, false, Some(d)) => format!("Battery {}% · {d} left", b.percent),
                (_, false, None) => format!("Battery {}%", b.percent),
            };
            w.battery.set_tooltip_text(Some(&tip));
            set_class(&w.battery, "charging", b.charging || b.full);
            set_class(&w.battery, "low", b.percent <= 15 && !b.charging);
        }
    }

    fn draw_clock(&mut self, widgets: &Widgets) {
        let now = chrono::Local::now();
        let date = now.format("%a %-d %b").to_string();
        if date != self.date {
            widgets.clock_date.set_label(&date);
            self.date = date;
        }
        let time = now.format("%H:%M").to_string();
        if time != self.time {
            widgets.clock_time.set_label(&time);
            self.time = time;
        }
    }
}

/// Runs `argv` without blocking the GTK main loop; GLib reaps the child asynchronously.
pub fn spawn_detached(argv: &[&str]) {
    let os_args: Vec<&std::ffi::OsStr> = argv.iter().map(std::ffi::OsStr::new).collect();
    match gio::Subprocess::newv(&os_args, gio::SubprocessFlags::NONE) {
        Ok(proc) => proc.wait_async(gio::Cancellable::NONE, |_| {}),
        Err(e) => eprintln!("couldn't run {}: {e}", argv.first().copied().unwrap_or("")),
    }
}

/// Runs `argv` without blocking, then runs `on_done` on the GTK main loop when the child exits.
pub fn spawn_detached_then(argv: &[&str], on_done: impl FnOnce() + 'static) {
    let os_args: Vec<&std::ffi::OsStr> = argv.iter().map(std::ffi::OsStr::new).collect();
    match gio::Subprocess::newv(&os_args, gio::SubprocessFlags::NONE) {
        Ok(proc) => proc.wait_async(gio::Cancellable::NONE, move |_| on_done()),
        Err(e) => eprintln!("couldn't run {}: {e}", argv.first().copied().unwrap_or("")),
    }
}

/// A Material Symbols Rounded glyph label.
fn symbol(name: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(name)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .xalign(0.5)
        .yalign(0.5)
        .css_classes(["symbol"])
        .build()
}

/// An icon button holding a Material Symbols Rounded glyph.
fn ctrl_button(icon: &str, classes: &[&str]) -> (gtk::Button, gtk::Label) {
    let glyph = symbol(icon);
    let btn = gtk::Button::builder()
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .css_classes(classes)
        .build();
    btn.set_child(Some(&glyph));
    (btn, glyph)
}

fn set_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}

fn on_right_click(widget: &impl IsA<gtk::Widget>, run: fn()) {
    let click = gtk::GestureClick::builder().button(3).build();
    click.connect_pressed(move |_, _, _, _| run());
    widget.add_controller(click);
}

/// Scrolling up or down over `widget` calls `step(up)`, once per notch.
fn on_scroll(widget: &impl IsA<gtk::Widget>, step: fn(bool)) {
    let scroll = gtk::EventControllerScroll::new(
        gtk::EventControllerScrollFlags::VERTICAL | gtk::EventControllerScrollFlags::DISCRETE,
    );
    scroll.connect_scroll(move |_, _, dy| {
        if dy != 0.0 {
            step(dy < 0.0);
        }
        glib::Propagation::Stop
    });
    widget.add_controller(scroll);
}

const APP_ID: &str = "one.gatica.CosmosShell";
const POWER_ACTION: &str = "power-menu";

fn main() {
    let dev = std::env::var_os("COSMOS_SHELL_DEV").is_some();
    match std::env::args().nth(1).as_deref() {
        None if dev => run_dev(),
        None => RelmApp::new(APP_ID).run::<Bar>(()),
        Some("--dev") => run_dev(),
        Some("power") => remote(POWER_ACTION),
        Some(other) => {
            eprintln!("unknown command {other:?}; usage: cosmos-shell [--dev | power]");
            std::process::exit(2);
        }
    }
}

/// Runs a non-unique instance alongside the systemd bar for local styling/code iteration.
fn run_dev() {
    let app = gtk::Application::new(Some(APP_ID), gio::ApplicationFlags::NON_UNIQUE);
    RelmApp::from_app(app).with_args(vec![]).run::<Bar>(());
}

/// Runs `action` in the cosmos-shell already running, over D-Bus (GApplication's own remote actions).
fn remote(action: &str) {
    let app = gio::Application::new(Some(APP_ID), gio::ApplicationFlags::empty());
    if let Err(e) = app.register(gio::Cancellable::NONE) {
        eprintln!("couldn't reach the session bus: {e}");
        std::process::exit(1);
    }
    if !app.is_remote() {
        eprintln!("cosmos-shell isn't running");
        std::process::exit(1);
    }
    app.activate_action(action, None);
    if let Some(bus) = app.dbus_connection() {
        let _ = bus.flush_sync(gio::Cancellable::NONE);
    }
}
