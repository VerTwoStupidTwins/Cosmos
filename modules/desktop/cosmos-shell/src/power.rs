//! The power menu: a card over a dimmed screen with lock, suspend, log out, reboot and shut down. Log out, reboot and
//! shut down arm on the first press and act on a second within three seconds. Arrows or Tab move, Enter or Space
//! presses, each action's letter presses it, Esc or a click outside closes. It opens on the focused screen.

use std::time::Duration;

use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, glib};
use relm4::{ComponentParts, ComponentSender, SimpleComponent};

/// How long an armed action waits for its confirming press.
const ARM_TIME: Duration = Duration::from_secs(3);

struct Action {
    key: char,
    label: &'static str,
    icon: &'static str,
    tone: &'static str,
    confirm: bool,
    command: &'static [&'static str],
}

const ACTIONS: [Action; 5] = [
    // hypridle answers with hyprlock (lock_cmd).
    Action {
        key: 'L',
        label: "Lock",
        icon: "lock",
        tone: "tone-primary",
        confirm: false,
        command: &["loginctl", "lock-session"],
    },
    // hypridle locks first (before_sleep_cmd).
    Action {
        key: 'S',
        label: "Suspend",
        icon: "bedtime",
        tone: "tone-primary",
        confirm: false,
        command: &["systemctl", "suspend"],
    },
    Action {
        key: 'E',
        label: "Log out",
        icon: "logout",
        tone: "tone-tertiary",
        confirm: true,
        command: &["niri", "msg", "action", "quit", "--skip-confirmation"],
    },
    Action {
        key: 'R',
        label: "Reboot",
        icon: "restart_alt",
        tone: "tone-error",
        confirm: true,
        command: &["systemctl", "reboot"],
    },
    Action {
        key: 'P',
        label: "Shut down",
        icon: "power_settings_new",
        tone: "tone-error",
        confirm: true,
        command: &["systemctl", "poweroff"],
    },
];

#[derive(Debug)]
pub enum PowerMsg {
    Toggle,
    Close,
    Select(usize),
    /// Moves the selection by one, wrapping.
    Step(bool),
    Press(usize),
    PressSelected,
    /// The arming with this number ran out (a newer arming makes it stale).
    Disarm(u32),
}

pub struct PowerMenu {
    open: bool,
    current: usize,
    armed: Option<usize>,
    /// Counts armings, so a stale disarm timer does nothing.
    arming: u32,
}

pub struct PowerWidgets {
    tiles: Vec<gtk::Button>,
    labels: Vec<gtk::Label>,
    status: gtk::Label,
    who: String,
}

impl SimpleComponent for PowerMenu {
    type Input = PowerMsg;
    type Output = ();
    type Init = ();
    type Root = gtk::Window;
    type Widgets = PowerWidgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder().css_classes(["cosmos-power"]).build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-power"));
        window.set_layer(Layer::Overlay);
        for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
            window.set_anchor(edge, true);
        }
        window.set_exclusive_zone(-1);
        window.set_keyboard_mode(KeyboardMode::Exclusive);

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(16)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .css_classes(["card"])
            .build();

        let header = gtk::Box::builder().spacing(12).build();
        let title = gtk::Label::builder()
            .label("Power")
            .css_classes(["title"])
            .xalign(0.0)
            .hexpand(true)
            .build();
        let status = gtk::Label::builder()
            .css_classes(["status"])
            .valign(gtk::Align::Center)
            .build();
        header.append(&title);
        header.append(&status);

        let row = gtk::Box::builder()
            .spacing(12)
            .css_classes(["tiles"])
            .build();
        let mut tiles = Vec::new();
        let mut labels = Vec::new();
        for (i, action) in ACTIONS.iter().enumerate() {
            // The window handles keys, so the tiles take no focus (no focus ring beside the selection).
            let tile = gtk::Button::builder()
                .css_classes(["tile", action.tone])
                .focusable(false)
                .build();
            if action.confirm {
                tile.add_css_class("confirm");
            }
            let overlay = gtk::Overlay::new();
            let inner = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(10)
                .halign(gtk::Align::Center)
                .valign(gtk::Align::Center)
                .hexpand(true)
                .vexpand(true)
                .build();
            let badge = gtk::Box::builder()
                .halign(gtk::Align::Center)
                .valign(gtk::Align::Center)
                .css_classes(["icon-badge"])
                .build();
            let icon = gtk::Label::builder()
                .label(action.icon)
                .hexpand(true)
                .vexpand(true)
                .halign(gtk::Align::Center)
                .valign(gtk::Align::Center)
                .xalign(0.5)
                .yalign(0.5)
                .css_classes(["symbol", "tile-icon"])
                .build();
            badge.append(&icon);
            let label = gtk::Label::builder()
                .label(action.label)
                .halign(gtk::Align::Center)
                .css_classes(["tile-label"])
                .build();
            let key = gtk::Label::builder()
                .label(action.key.to_string())
                .halign(gtk::Align::Center)
                .css_classes(["key"])
                .build();
            // While armed, this drains along the bottom until it disarms (style.css).
            let strip = gtk::Box::builder()
                .halign(gtk::Align::Center)
                .valign(gtk::Align::End)
                .margin_bottom(6)
                .css_classes(["strip"])
                .build();
            inner.append(&badge);
            inner.append(&label);
            inner.append(&key);
            overlay.set_child(Some(&inner));
            overlay.add_overlay(&strip);
            tile.set_child(Some(&overlay));

            let s = sender.clone();
            tile.connect_clicked(move |_| s.input(PowerMsg::Press(i)));
            let hover = gtk::EventControllerMotion::new();
            let s = sender.clone();
            hover.connect_enter(move |_, _, _| s.input(PowerMsg::Select(i)));
            tile.add_controller(hover);

            row.append(&tile);
            tiles.push(tile);
            labels.push(label);
        }

        let hint = gtk::Label::builder()
            .label("←→ select  ·  ⏎ or letter  ·  Esc close")
            .css_classes(["hint"])
            .xalign(1.0)
            .build();

        card.append(&header);
        card.append(&row);
        card.append(&hint);
        window.set_child(Some(&card));

        // A click outside the card closes. The card swallows its own clicks, so only the dimmed part reaches this.
        let swallow = gtk::GestureClick::new();
        swallow.connect_pressed(|g, _, _, _| {
            g.set_state(gtk::EventSequenceState::Claimed);
        });
        card.add_controller(swallow);
        let outside = gtk::GestureClick::new();
        let s = sender.clone();
        outside.connect_released(move |_, _, _, _| s.input(PowerMsg::Close));
        window.add_controller(outside);

        // In the capture phase, ahead of GTK's own Tab and arrow navigation.
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let s = sender.clone();
        keys.connect_key_pressed(move |_, key, _, _| {
            let msg = match key {
                gdk::Key::Escape => PowerMsg::Close,
                gdk::Key::Left | gdk::Key::ISO_Left_Tab => PowerMsg::Step(false),
                gdk::Key::Right | gdk::Key::Tab => PowerMsg::Step(true),
                gdk::Key::Return | gdk::Key::KP_Enter | gdk::Key::space => PowerMsg::PressSelected,
                _ => {
                    let Some(c) = key.to_unicode().map(|c| c.to_ascii_uppercase()) else {
                        return glib::Propagation::Proceed;
                    };
                    match ACTIONS.iter().position(|a| a.key == c) {
                        Some(i) => PowerMsg::Press(i),
                        None => return glib::Propagation::Proceed,
                    }
                }
            };
            s.input(msg);
            glib::Propagation::Stop
        });
        window.add_controller(keys);

        let model = PowerMenu {
            open: false,
            current: 0,
            armed: None,
            arming: 0,
        };
        let widgets = PowerWidgets {
            tiles,
            labels,
            status,
            who: format!(
                "{}@{}",
                glib::user_name().to_string_lossy(),
                glib::host_name()
            ),
        };
        ComponentParts { model, widgets }
    }

    fn update(&mut self, msg: PowerMsg, sender: ComponentSender<Self>) {
        match msg {
            PowerMsg::Toggle => {
                self.open = !self.open;
                self.current = 0;
                self.disarm();
            }
            PowerMsg::Close => {
                self.open = false;
                self.disarm();
            }
            PowerMsg::Select(i) => {
                self.current = i;
                if self.armed.is_some_and(|a| a != i) {
                    self.disarm();
                }
            }
            PowerMsg::Step(forward) => {
                let n = ACTIONS.len();
                self.current = (self.current + if forward { 1 } else { n - 1 }) % n;
                if self.armed.is_some_and(|a| a != self.current) {
                    self.disarm();
                }
            }
            PowerMsg::PressSelected => self.press(self.current, &sender),
            PowerMsg::Press(i) => self.press(i, &sender),
            PowerMsg::Disarm(n) => {
                if n == self.arming {
                    self.armed = None;
                }
            }
        }
    }

    fn update_view(&self, widgets: &mut PowerWidgets, _: ComponentSender<Self>) {
        let window = widgets.tiles[0].root().and_downcast::<gtk::Window>();
        if let Some(window) = &window
            && window.is_visible() != self.open
        {
            window.set_visible(self.open);
            // Re-adding the class restarts the card's pop-in animation (style.css).
            if let Some(card) = window.child() {
                set_class(&card, "shown", self.open);
            }
        }

        for (i, (tile, label)) in widgets.tiles.iter().zip(&widgets.labels).enumerate() {
            set_class(tile, "selected", i == self.current);
            set_class(tile, "armed", self.armed == Some(i));
            label.set_label(if self.armed == Some(i) {
                "Confirm"
            } else {
                ACTIONS[i].label
            });
        }

        match self.armed {
            Some(i) => {
                widgets.status.set_label(&format!(
                    "Press again to {}",
                    ACTIONS[i].label.to_lowercase()
                ));
                widgets.status.add_css_class("warning");
            }
            None => {
                widgets.status.set_label(&widgets.who);
                widgets.status.remove_css_class("warning");
            }
        }
    }
}

impl PowerMenu {
    fn disarm(&mut self) {
        if self.armed.take().is_some() {
            self.arming = self.arming.wrapping_add(1);
        }
    }

    fn press(&mut self, i: usize, sender: &ComponentSender<Self>) {
        self.current = i;
        if ACTIONS[i].confirm && self.armed != Some(i) {
            self.armed = Some(i);
            self.arming = self.arming.wrapping_add(1);
            let n = self.arming;
            let s = sender.input_sender().clone();
            glib::timeout_add_local_once(ARM_TIME, move || s.emit(PowerMsg::Disarm(n)));
            return;
        }
        self.open = false;
        self.disarm();
        crate::spawn_detached(ACTIONS[i].command);
    }
}

fn set_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}
