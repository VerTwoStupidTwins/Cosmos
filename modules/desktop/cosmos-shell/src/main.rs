//! cosmos-shell: the desktop's bar, in Rust (GTK4 + relm4 + gtk4-layer-shell), on its way to replacing the
//! Quickshell one piece by piece. For now a top bar on the first screen: niri's workspaces and the focused window's
//! title, the clock, the status island and swaync's notification count; and the power menu (`cosmos-shell power`).
//!
//! Styling is CSS, reloaded whenever its files change, so looks can be tuned without a rebuild:
//! - style.css, built in, or the file named by $COSMOS_SHELL_STYLE (point it at the repo copy while working on it);
//! - $XDG_STATE_HOME/theme/cosmos-shell.css, the wallpaper's colours as Material 3 role names (theme.nix);
//! - $XDG_CONFIG_HOME/cosmos-shell/style.css, if it exists, for local overrides.

mod niri;
mod notifications;
mod power;
mod status;
mod style;

use std::time::Duration;

use gtk4_layer_shell::{Edge, Layer, LayerShell};
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, gio, glib};
use relm4::{
    Component, ComponentController, ComponentParts, ComponentSender, Controller, RelmApp,
    SimpleComponent,
};

use crate::niri::NiriView;
use crate::power::{PowerMenu, PowerMsg};
use crate::status::{Bluetooth, Status};

#[derive(Debug)]
enum Msg {
    Niri(NiriView),
    Notifications { count: u32, dnd: bool },
    Status(Status),
    Tick,
    PowerMenu,
}

struct Bar {
    /// The connector of the screen this bar is on (eDP-1), to pick its workspaces.
    output: Option<String>,
    niri: NiriView,
    count: u32,
    dnd: bool,
    status: Status,
    power: Controller<PowerMenu>,
}

struct Widgets {
    workspaces: gtk::Box,
    title: gtk::Label,
    clock: gtk::Label,
    bell: gtk::Image,
    count: gtk::Label,
    volume: gtk::Button,
    brightness: gtk::Image,
    bluetooth: gtk::Button,
    battery: gtk::Box,
    battery_icon: gtk::Image,
    battery_label: gtk::Label,
}

impl SimpleComponent for Bar {
    type Input = Msg;
    type Output = ();
    type Init = ();
    type Root = gtk::Window;
    type Widgets = Widgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder().css_classes(["cosmos-bar"]).build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        let monitor = gdk::Display::default()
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

        // [ workspaces · title ]      [ clock ]      [ notifications ]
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
            .build();
        start.append(&workspaces);
        start.append(&title);

        let clock = gtk::Label::builder().css_classes(["clock"]).build();

        // The right island: volume, brightness, Bluetooth, battery, notifications, power.
        let end = gtk::Box::builder().spacing(2).css_classes(["end"]).build();

        let volume = item("audio-volume-high-symbolic");
        volume.connect_clicked(|_| status::panel("audio"));
        on_right_click(&volume, status::toggle_mute);
        on_scroll(&volume, status::volume_step);

        let brightness = gtk::Image::from_icon_name("display-brightness-symbolic");
        brightness.add_css_class("item");
        on_scroll(&brightness, status::brightness_step);

        let bluetooth = item("bluetooth-active-symbolic");
        bluetooth.connect_clicked(|_| status::panel("bluetooth"));

        let battery = gtk::Box::builder()
            .spacing(4)
            .css_classes(["item", "battery"])
            .build();
        let battery_icon = gtk::Image::from_icon_name("battery-missing-symbolic");
        let battery_label = gtk::Label::new(None);
        battery.append(&battery_icon);
        battery.append(&battery_label);

        let power = item("system-shutdown-symbolic");
        power.set_tooltip_text(Some("Power"));
        let s = sender.clone();
        power.connect_clicked(move |_| s.input(Msg::PowerMenu));

        let chip = gtk::Button::builder()
            .css_classes(["item", "notifications"])
            .build();
        let chip_box = gtk::Box::builder().spacing(6).build();
        let bell = gtk::Image::from_icon_name("notifications-symbolic");
        let count = gtk::Label::new(None);
        chip_box.append(&bell);
        chip_box.append(&count);
        chip.set_child(Some(&chip_box));
        chip.connect_clicked(|_| notifications::toggle_panel());
        on_right_click(&chip, notifications::toggle_dnd);

        for w in [
            volume.upcast_ref::<gtk::Widget>(),
            brightness.upcast_ref(),
            bluetooth.upcast_ref(),
            battery.upcast_ref(),
            chip.upcast_ref(),
            power.upcast_ref(),
        ] {
            end.append(w);
        }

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

        let model = Bar {
            output: monitor.and_then(|m| m.connector()).map(|c| c.to_string()),
            niri: NiriView::default(),
            count: 0,
            dnd: false,
            status: Status::default(),
            power: PowerMenu::builder().launch(()).detach(),
        };
        let widgets = Widgets {
            workspaces,
            title,
            clock,
            bell,
            count,
            volume,
            brightness,
            bluetooth,
            battery,
            battery_icon,
            battery_label,
        };
        model.draw_clock(&widgets);
        window.present();
        ComponentParts { model, widgets }
    }

    fn update(&mut self, msg: Msg, _: ComponentSender<Self>) {
        match msg {
            Msg::Niri(view) => self.niri = view,
            Msg::Notifications { count, dnd } => (self.count, self.dnd) = (count, dnd),
            Msg::Status(status) => self.status = status,
            Msg::Tick => {}
            Msg::PowerMenu => self.power.emit(PowerMsg::Toggle),
        }
    }

    fn update_view(&self, widgets: &mut Widgets, _: ComponentSender<Self>) {
        self.draw_clock(widgets);

        // Workspaces: rebuilt on every change, there are only a handful.
        while let Some(child) = widgets.workspaces.first_child() {
            widgets.workspaces.remove(&child);
        }
        for ws in self.niri.workspaces_on(self.output.as_deref()) {
            let pill = gtk::Button::builder()
                .css_classes(["ws"])
                .valign(gtk::Align::Center)
                .build();
            if ws.focused {
                pill.add_css_class("focused");
            } else if ws.active {
                pill.add_css_class("active");
            }
            if ws.urgent {
                pill.add_css_class("urgent");
            }
            if ws.occupied {
                pill.add_css_class("occupied");
            }
            pill.set_tooltip_text(Some(&ws.label));
            let id = ws.id;
            pill.connect_clicked(move |_| niri::focus_workspace(id));
            widgets.workspaces.append(&pill);
        }

        widgets.title.set_label(&self.niri.title);
        widgets.title.set_visible(!self.niri.title.is_empty());

        widgets.bell.set_icon_name(Some(if self.dnd {
            "notifications-disabled-symbolic"
        } else {
            "notifications-symbolic"
        }));
        widgets.count.set_label(&self.count.to_string());
        widgets.count.set_visible(self.count > 0);
        self.draw_status(widgets);
    }
}

impl Bar {
    fn draw_status(&self, w: &Widgets) {
        let s = &self.status;

        w.volume.set_visible(s.volume.is_some());
        if let Some(v) = s.volume {
            let icon = match (s.muted, v) {
                (true, _) | (_, 0) => "audio-volume-muted-symbolic",
                (_, ..=33) => "audio-volume-low-symbolic",
                (_, ..=66) => "audio-volume-medium-symbolic",
                _ => "audio-volume-high-symbolic",
            };
            w.volume.set_icon_name(icon);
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
        let (icon, tip) = match s.bluetooth {
            Bluetooth::Off => ("bluetooth-disabled-symbolic", "Bluetooth off"),
            Bluetooth::Connected => ("bluetooth-active-symbolic", "Bluetooth connected"),
            _ => ("bluetooth-active-symbolic", "Bluetooth on"),
        };
        w.bluetooth.set_icon_name(icon);
        w.bluetooth.set_tooltip_text(Some(tip));
        if s.bluetooth == Bluetooth::Connected {
            w.bluetooth.add_css_class("on");
        } else {
            w.bluetooth.remove_css_class("on");
        }

        w.battery.set_visible(s.battery.is_some());
        if let Some(b) = &s.battery {
            let level = (b.percent + 5) / 10 * 10;
            let icon = if b.full {
                "battery-full-charged-symbolic".to_string()
            } else if b.charging {
                format!("battery-level-{level}-charging-symbolic")
            } else {
                format!("battery-level-{level}-symbolic")
            };
            w.battery_icon.set_icon_name(Some(&icon));
            w.battery_label.set_label(&format!("{}%", b.percent));
            if b.percent <= 15 && !b.charging {
                w.battery.add_css_class("low");
            } else {
                w.battery.remove_css_class("low");
            }
        }
    }

    fn draw_clock(&self, widgets: &Widgets) {
        widgets
            .clock
            .set_label(&chrono::Local::now().format("%a %-d %b  %H:%M").to_string());
    }
}

/// A flat icon button for the right island.
fn item(icon: &str) -> gtk::Button {
    gtk::Button::builder()
        .icon_name(icon)
        .css_classes(["item"])
        .build()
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
    match std::env::args().nth(1).as_deref() {
        None => RelmApp::new(APP_ID).run::<Bar>(()),
        Some("power") => remote(POWER_ACTION),
        Some(other) => {
            eprintln!("unknown command {other:?}; usage: cosmos-shell [power]");
            std::process::exit(2);
        }
    }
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
