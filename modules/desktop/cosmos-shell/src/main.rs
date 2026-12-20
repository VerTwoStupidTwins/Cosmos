//! cosmos-shell: the desktop's bar, in Rust (GTK4 + relm4 + gtk4-layer-shell), on its way to replacing the
//! Quickshell one piece by piece. Top bar with niri workspaces & window title, media readout, centered clock,
//! contextual badges (recorder, privacy, caffeine, night light, removable drives, pen battery), system tray,
//! status controls (volume, brightness, network, Bluetooth), battery, swaync notifications, and power menu.
//!
//! Styling is CSS, reloaded whenever its files change, so looks can be tuned without a rebuild:
//! - style.css, built in, or the file named by $COSMOS_SHELL_STYLE (point it at the repo copy while working on it);
//! - $XDG_STATE_HOME/theme/cosmos-shell.css, the wallpaper's colours as Material 3 role names (theme.nix);
//! - $XDG_CONFIG_HOME/cosmos-shell/style.css, if it exists, for local overrides.
//!
//! Pass `--dev` (or set $COSMOS_SHELL_DEV) to run a non-unique instance alongside the running systemd bar.

mod activity;
mod backends;
mod niri;
mod notifications;
mod power;
mod quick_settings;
mod recorder;
mod status;
mod style;
mod toggles;
mod tray;

use std::collections::HashMap;
use std::time::Duration;

use gtk4_layer_shell::{Edge, Layer, LayerShell};
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, gio, glib};
use relm4::{Component, ComponentController, ComponentParts, ComponentSender, Controller, RelmApp};

use crate::activity::{Activity, ActivityUpdate};
use crate::niri::NiriView;
use crate::power::{PowerMenu, PowerMsg};
use crate::quick_settings::{Page as QsPage, QuickSettings, QuickSettingsMsg, QuickSettingsOutput};
use crate::recorder::{Mode as RecMode, RecState, Recorder};
use crate::status::{Bluetooth, Network, Status, StatusUpdate};
use crate::toggles::{Caffeine, NightLight};

#[derive(Debug)]
enum Msg {
    Niri(NiriView),
    Notifications { count: u32, dnd: bool },
    Status(StatusUpdate),
    Activity(ActivityUpdate),
    Rec(RecState),
    Tick,
    MonitorsChanged,
    PowerMenu,
    QuickSettings(QsPage),
    ToggleCaffeine,
    ToggleNightLight,
    RecordToggle(RecMode),
    RecordStop,
    MediaPlayPause,
    MediaStep(bool),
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
    activity: Activity,
    rec_state: RecState,
    caffeine: Caffeine,
    night_light: NightLight,
    recorder: Recorder,
    qs: Controller<QuickSettings>,
    power: Controller<PowerMenu>,
}

struct Widgets {
    start: gtk::Box,
    workspaces: gtk::Box,
    /// Persistent workspace buttons keyed by niri workspace id so CSS transitions animate in place.
    ws_buttons: HashMap<u64, gtk::Button>,
    ws_order: Vec<u64>,
    title: gtk::Label,
    media: gtk::Button,
    media_icon: gtk::Label,
    media_label: gtk::Label,
    clock_date: gtk::Label,
    clock_time: gtk::Label,
    badges: gtk::Box,
    rec: gtk::Button,
    rec_label: gtk::Label,
    privacy: gtk::Box,
    privacy_mic: gtk::Label,
    privacy_cam: gtk::Label,
    privacy_scr: gtk::Label,
    caffeine: gtk::Button,
    night_light: gtk::Button,
    drives: gtk::Button,
    drives_label: gtk::Label,
    pen: gtk::Button,
    pen_label: gtk::Label,
    notifications: gtk::Button,
    bell: gtk::Label,
    count: gtk::Label,
    controls: gtk::Box,
    volume: gtk::Button,
    volume_icon: gtk::Label,
    brightness: gtk::Button,
    network: gtk::Button,
    network_icon: gtk::Label,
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

        let bar = gtk::CenterBox::builder().css_classes(["bar"]).build();

        // ---- Left side: workspaces + title island, plus media island when active ----
        let start_area = gtk::Box::builder().spacing(8).build();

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
            .max_width_chars(36)
            .visible(false)
            .build();
        start.append(&workspaces);
        start.append(&title);

        let media = gtk::Button::builder()
            .css_classes(["media-island"])
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        let media_box = gtk::Box::builder()
            .spacing(6)
            .valign(gtk::Align::Center)
            .build();
        let media_icon = symbol("play_arrow");
        let media_label = gtk::Label::builder()
            .css_classes(["media-label"])
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .max_width_chars(20)
            .build();
        media_box.append(&media_icon);
        media_box.append(&media_label);
        media.set_child(Some(&media_box));
        media.connect_clicked(|_| {
            spawn_detached(&["qs", "-c", "bar", "ipc", "call", "media", "toggle"])
        });
        let s = sender.clone();
        on_right_click_cb(&media, move || s.input(Msg::MediaPlayPause));
        let s = sender.clone();
        on_scroll_cb(&media, move |up| s.input(Msg::MediaStep(up)));

        start_area.append(&start);
        start_area.append(&media);

        // ---- Center: clock island (always dead-center) ----
        let clock = gtk::Box::builder()
            .spacing(8)
            .valign(gtk::Align::Center)
            .css_classes(["clock"])
            .build();
        let clock_date = gtk::Label::builder().css_classes(["clock-date"]).build();
        let clock_time = gtk::Label::builder().css_classes(["clock-time"]).build();
        clock.append(&clock_date);
        clock.append(&clock_time);

        // ---- Right side: contextual active badges, system tray island, and status island ----
        let end_area = gtk::Box::builder().spacing(8).build();

        let badges = gtk::Box::builder()
            .spacing(6)
            .valign(gtk::Align::Center)
            .css_classes(["badges"])
            .visible(false)
            .build();

        let rec = gtk::Button::builder()
            .css_classes(["badge", "rec"])
            .valign(gtk::Align::Center)
            .visible(false)
            .tooltip_text("Recording · click to stop")
            .build();
        let rec_box = gtk::Box::builder()
            .spacing(5)
            .valign(gtk::Align::Center)
            .build();
        let rec_icon = symbol("radio_button_checked");
        let rec_label = gtk::Label::builder().css_classes(["badge-label"]).build();
        rec_box.append(&rec_icon);
        rec_box.append(&rec_label);
        rec.set_child(Some(&rec_box));
        let s = sender.clone();
        rec.connect_clicked(move |_| s.input(Msg::RecordStop));

        let privacy = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .css_classes(["badge", "privacy"])
            .visible(false)
            .build();
        let privacy_mic = symbol("mic");
        privacy_mic.set_visible(false);
        let privacy_cam = symbol("videocam");
        privacy_cam.set_visible(false);
        let privacy_scr = symbol("screen_share");
        privacy_scr.set_visible(false);
        privacy.append(&privacy_mic);
        privacy.append(&privacy_cam);
        privacy.append(&privacy_scr);

        let (caffeine, _) = ctrl_button("coffee", &["badge", "caffeine"]);
        caffeine.set_visible(false);
        caffeine.set_tooltip_text(Some("Caffeine on · click to disable"));
        let s = sender.clone();
        caffeine.connect_clicked(move |_| s.input(Msg::ToggleCaffeine));

        let (night_light, _) = ctrl_button("bedtime", &["badge", "nightlight"]);
        night_light.set_visible(false);
        night_light.set_tooltip_text(Some("Night light (4500 K) · click to disable"));
        let s = sender.clone();
        night_light.connect_clicked(move |_| s.input(Msg::ToggleNightLight));

        let drives = gtk::Button::builder()
            .css_classes(["badge", "drives"])
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        let drives_box = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .build();
        let drives_icon = symbol("usb");
        let drives_label = gtk::Label::builder()
            .css_classes(["badge-label"])
            .visible(false)
            .build();
        drives_box.append(&drives_icon);
        drives_box.append(&drives_label);
        drives.set_child(Some(&drives_box));
        drives.connect_clicked(|_| {
            spawn_detached(&["qs", "-c", "bar", "ipc", "call", "drives", "toggle"])
        });

        let pen = gtk::Button::builder()
            .css_classes(["badge", "pen"])
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        let pen_box = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .build();
        let pen_icon = symbol("stylus_note");
        let pen_label = gtk::Label::builder().css_classes(["badge-label"]).build();
        pen_box.append(&pen_icon);
        pen_box.append(&pen_label);
        pen.set_child(Some(&pen_box));
        pen.connect_clicked(|_| spawn_detached(&["qs", "-c", "bar", "ipc", "call", "pen", "menu"]));

        badges.append(&rec);
        badges.append(&privacy);
        badges.append(&caffeine);
        badges.append(&night_light);
        badges.append(&drives);
        badges.append(&pen);

        let tray_box = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .css_classes(["tray"])
            .visible(false)
            .build();

        let end = gtk::Box::builder().spacing(6).css_classes(["end"]).build();

        let controls = gtk::Box::builder()
            .spacing(2)
            .css_classes(["controls"])
            .visible(false)
            .build();

        let (volume, volume_icon) = ctrl_button("volume_up", &["ctrl"]);
        volume.set_visible(false);
        let s = sender.clone();
        volume.connect_clicked(move |_| s.input(Msg::QuickSettings(QsPage::Audio)));
        on_right_click(&volume, status::toggle_mute);
        on_scroll(&volume, status::volume_step);

        let (brightness, _) = ctrl_button("light_mode", &["ctrl"]);
        brightness.set_visible(false);
        let s = sender.clone();
        brightness.connect_clicked(move |_| s.input(Msg::QuickSettings(QsPage::Home)));
        on_scroll(&brightness, status::brightness_step);

        let (network, network_icon) = ctrl_button("wifi", &["ctrl"]);
        network.set_visible(false);
        let s = sender.clone();
        network.connect_clicked(move |_| s.input(Msg::QuickSettings(QsPage::Network)));

        let (bluetooth, bluetooth_icon) = ctrl_button("bluetooth", &["ctrl"]);
        bluetooth.set_visible(false);
        let s = sender.clone();
        bluetooth.connect_clicked(move |_| s.input(Msg::QuickSettings(QsPage::Bluetooth)));

        controls.append(&volume);
        controls.append(&brightness);
        controls.append(&network);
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

        let (settings, _) = ctrl_button("tune", &["settings-btn"]);
        settings.set_tooltip_text(Some("Quick Settings"));
        let s = sender.clone();
        settings.connect_clicked(move |_| s.input(Msg::QuickSettings(QsPage::Home)));

        let (power, _) = ctrl_button("power_settings_new", &["power-btn"]);
        power.set_tooltip_text(Some("Power"));
        let s = sender.clone();
        power.connect_clicked(move |_| s.input(Msg::PowerMenu));

        end.append(&controls);
        end.append(&battery);
        end.append(&notifications);
        end.append(&settings);
        end.append(&power);

        end_area.append(&badges);
        end_area.append(&tray_box);
        end_area.append(&end);

        bar.set_start_widget(Some(&start_area));
        bar.set_center_widget(Some(&clock));
        bar.set_end_widget(Some(&end_area));
        window.set_child(Some(&bar));

        style::load();

        // Start background watchers and the system tray host.
        niri::follow(sender.input_sender().clone(), Msg::Niri);
        notifications::follow(sender.input_sender().clone(), |count, dnd| {
            Msg::Notifications { count, dnd }
        });
        status::follow(sender.input_sender().clone(), Msg::Status);
        activity::follow(sender.input_sender().clone(), Msg::Activity);
        tray::mount(&tray_box);

        let tick = sender.input_sender().clone();
        glib::timeout_add_local(Duration::from_secs(1), move || {
            tick.emit(Msg::Tick);
            glib::ControlFlow::Continue
        });

        // Remote GApplication actions (`cosmos-shell power | settings | audio | network | bluetooth | ...`).
        register_action(POWER_ACTION, &sender, || Msg::PowerMenu);
        register_action(SETTINGS_ACTION, &sender, || {
            Msg::QuickSettings(QsPage::Home)
        });
        register_action(AUDIO_ACTION, &sender, || Msg::QuickSettings(QsPage::Audio));
        register_action(NETWORK_ACTION, &sender, || {
            Msg::QuickSettings(QsPage::Network)
        });
        register_action(BLUETOOTH_ACTION, &sender, || {
            Msg::QuickSettings(QsPage::Bluetooth)
        });
        register_action(CAFFEINE_ACTION, &sender, || Msg::ToggleCaffeine);
        register_action(NIGHTLIGHT_ACTION, &sender, || Msg::ToggleNightLight);
        register_action(RECORD_REGION_ACTION, &sender, || {
            Msg::RecordToggle(RecMode::Region)
        });
        register_action(RECORD_SCREEN_ACTION, &sender, || {
            Msg::RecordToggle(RecMode::Screen)
        });
        register_action(RECORD_STOP_ACTION, &sender, || Msg::RecordStop);

        let output = monitor
            .as_ref()
            .and_then(|m| m.connector())
            .map(|c| c.to_string());
        let night_light_mgr = NightLight::restore();
        let recorder = Recorder::new(sender.input_sender().clone(), Msg::Rec);
        let qs =
            QuickSettings::builder()
                .launch(())
                .forward(sender.input_sender(), |out| match out {
                    QuickSettingsOutput::ToggleCaffeine => Msg::ToggleCaffeine,
                    QuickSettingsOutput::ToggleNightLight => Msg::ToggleNightLight,
                    QuickSettingsOutput::OpenPowerMenu => Msg::PowerMenu,
                });

        let mut model = Bar {
            monitor,
            output,
            niri: NiriView::default(),
            date: String::new(),
            time: String::new(),
            count: 0,
            dnd: false,
            status: Status::default(),
            activity: Activity::default(),
            rec_state: RecState::Idle,
            caffeine: Caffeine::default(),
            night_light: night_light_mgr,
            recorder,
            qs,
            power: PowerMenu::builder().launch(()).detach(),
        };
        let widgets = Widgets {
            start,
            workspaces,
            ws_buttons: HashMap::new(),
            ws_order: Vec::new(),
            title,
            media,
            media_icon,
            media_label,
            clock_date,
            clock_time,
            badges,
            rec,
            rec_label,
            privacy,
            privacy_mic,
            privacy_cam,
            privacy_scr,
            caffeine,
            night_light,
            drives,
            drives_label,
            pen,
            pen_label,
            notifications,
            bell,
            count,
            controls,
            volume,
            volume_icon,
            brightness,
            network,
            network_icon,
            bluetooth,
            bluetooth_icon,
            battery,
            battery_icon,
            battery_label,
        };
        model.draw_clock(&widgets);
        model.draw_badges(&widgets);
        model.sync_qs();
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
                self.draw_badges(widgets);
                self.sync_qs();
            }
            Msg::Activity(update) => {
                self.activity.apply(update);
                self.draw_media(widgets);
                self.draw_badges(widgets);
            }
            Msg::Rec(state) => {
                self.rec_state = state;
                self.draw_badges(widgets);
            }
            Msg::Tick => self.draw_clock(widgets),
            Msg::MonitorsChanged => {
                if self.sync_monitor(window) {
                    self.draw_niri(widgets);
                }
            }
            Msg::PowerMenu => {
                self.qs.emit(QuickSettingsMsg::Close);
                self.power.emit(PowerMsg::Toggle);
            }
            Msg::QuickSettings(page) => {
                self.power.emit(PowerMsg::Close);
                self.qs.emit(QuickSettingsMsg::TogglePage(page));
            }
            Msg::ToggleCaffeine => {
                self.caffeine.toggle();
                self.draw_badges(widgets);
                self.sync_qs();
            }
            Msg::ToggleNightLight => {
                self.night_light.toggle();
                self.draw_badges(widgets);
                self.sync_qs();
            }
            Msg::RecordToggle(mode) => self.recorder.toggle(mode),
            Msg::RecordStop => self.recorder.stop(),
            Msg::MediaPlayPause => {
                if let Some(m) = &self.activity.media {
                    activity::media_call(&m.bus_name, "PlayPause");
                }
            }
            Msg::MediaStep(up) => {
                if let Some(m) = &self.activity.media {
                    activity::media_call(&m.bus_name, if up { "Previous" } else { "Next" });
                }
            }
        }
    }
}

impl Bar {
    fn sync_qs(&self) {
        self.qs.emit(QuickSettingsMsg::Sync {
            status: self.status.clone(),
            caffeine: self.caffeine.is_active(),
            night_light: self.night_light.is_active(),
        });
    }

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

    fn draw_media(&self, w: &Widgets) {
        match &self.activity.media {
            Some(m) => {
                w.media.set_visible(true);
                w.title.set_max_width_chars(24);
                w.media_icon
                    .set_label(if m.playing { "pause" } else { "play_arrow" });
                let text = m.summary();
                w.media_label.set_label(&text);
                w.media.set_tooltip_text(Some(&format!(
                    "{text}\nClick: media panel · Right-click: play/pause · Scroll: track"
                )));
                set_class(&w.media, "playing", m.playing);
            }
            None => {
                w.media.set_visible(false);
                w.title.set_max_width_chars(36);
            }
        }
    }

    fn draw_badges(&self, w: &Widgets) {
        // Screen recorder badge.
        let rec_on = match self.rec_state {
            RecState::Recording { elapsed_secs } => {
                w.rec_label.set_label(&format!(
                    "{:02}:{:02}",
                    elapsed_secs / 60,
                    elapsed_secs % 60
                ));
                true
            }
            _ => false,
        };
        w.rec.set_visible(rec_on);

        // Privacy indicators (mic / camera / screen share).
        let p = &self.activity.privacy;
        let has_mic = !p.mic.is_empty();
        let has_cam = !p.camera.is_empty();
        let has_scr = !p.screen.is_empty();
        let priv_on = has_mic || has_cam || has_scr;
        w.privacy.set_visible(priv_on);
        w.privacy_mic.set_visible(has_mic);
        w.privacy_cam.set_visible(has_cam);
        w.privacy_scr.set_visible(has_scr);
        if priv_on {
            let mut lines = Vec::new();
            if has_mic {
                lines.push(format!("Mic: {}", p.mic.join(", ")));
            }
            if has_cam {
                lines.push(format!("Camera: {}", p.camera.join(", ")));
            }
            if has_scr {
                lines.push(format!("Screen: {}", p.screen.join(", ")));
            }
            w.privacy.set_tooltip_text(Some(&lines.join("\n")));
        }

        // Caffeine & Night Light.
        let caf_on = self.caffeine.is_active();
        w.caffeine.set_visible(caf_on);
        let nl_on = self.night_light.is_active();
        w.night_light.set_visible(nl_on);

        // Removable drives.
        let d = &self.activity.drives;
        let drv_on = d.total > 0;
        w.drives.set_visible(drv_on);
        if drv_on {
            w.drives_label.set_visible(d.total > 1);
            w.drives_label.set_label(&d.total.to_string());
            set_class(&w.drives, "mounted", d.mounted > 0);
            let tip = if d.mounted > 0 {
                format!("Drives ({} mounted): {}", d.mounted, d.names.join(", "))
            } else {
                format!("Drives: {}", d.names.join(", "))
            };
            w.drives.set_tooltip_text(Some(&tip));
        }

        // Stylus pen battery (2-in-1s like tenjin).
        let pen_on = self.status.pen.is_some();
        w.pen.set_visible(pen_on);
        if let Some(pct) = self.status.pen {
            w.pen_label.set_label(&format!("{pct}%"));
            set_class(&w.pen, "low", pct <= 15);
            w.pen
                .set_tooltip_text(Some(&format!("Stylus {pct}% · click for pen menu")));
        }

        w.badges
            .set_visible(rec_on || priv_on || caf_on || nl_on || drv_on || pen_on);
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

        w.network.set_visible(s.network != Network::Missing);
        let (net_icon, net_tip, net_off, net_on) = match &s.network {
            Network::Missing => ("wifi_off", String::new(), false, false),
            Network::Disconnected => ("wifi_off", "Disconnected".into(), true, false),
            Network::Wired { name } => ("lan", format!("Wired · {name}"), false, true),
            Network::Wifi { ssid, strength } => {
                let icon = match strength {
                    0..=20 => "signal_wifi_0_bar",
                    21..=45 => "network_wifi_1_bar",
                    46..=70 => "network_wifi_2_bar",
                    71..=89 => "network_wifi_3_bar",
                    _ => "wifi",
                };
                (icon, format!("{ssid} · {strength}%"), false, true)
            }
        };
        w.network_icon.set_label(net_icon);
        w.network.set_tooltip_text(Some(&net_tip));
        set_class(&w.network, "muted", net_off);
        set_class(&w.network, "on", net_on);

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
        // Check model state rather than `is_visible()`, which walks ancestors and stays false while `controls` is hidden.
        let visible_controls: Vec<&gtk::Button> = [
            (&w.volume, s.volume.is_some()),
            (&w.brightness, s.brightness.is_some()),
            (&w.network, s.network != Network::Missing),
            (&w.bluetooth, s.bluetooth != Bluetooth::Missing),
        ]
        .into_iter()
        .filter_map(|(btn, on)| on.then_some(btn))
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

fn register_action(name: &str, sender: &ComponentSender<Bar>, make: impl Fn() -> Msg + 'static) {
    let action = gio::SimpleAction::new(name, None);
    let s = sender.input_sender().clone();
    action.connect_activate(move |_, _| s.emit(make()));
    relm4::main_application().add_action(&action);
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
    on_right_click_cb(widget, run);
}

fn on_right_click_cb(widget: &impl IsA<gtk::Widget>, run: impl Fn() + 'static) {
    let click = gtk::GestureClick::builder().button(3).build();
    click.connect_pressed(move |_, _, _, _| run());
    widget.add_controller(click);
}

/// Scrolling up or down over `widget` calls `step(up)`, once per notch.
fn on_scroll(widget: &impl IsA<gtk::Widget>, step: fn(bool)) {
    on_scroll_cb(widget, step);
}

fn on_scroll_cb(widget: &impl IsA<gtk::Widget>, step: impl Fn(bool) + 'static) {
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
const SETTINGS_ACTION: &str = "quick-settings";
const AUDIO_ACTION: &str = "audio";
const NETWORK_ACTION: &str = "network";
const BLUETOOTH_ACTION: &str = "bluetooth";
const CAFFEINE_ACTION: &str = "caffeine";
const NIGHTLIGHT_ACTION: &str = "nightlight";
const RECORD_REGION_ACTION: &str = "record-region";
const RECORD_SCREEN_ACTION: &str = "record-screen";
const RECORD_STOP_ACTION: &str = "record-stop";

fn main() {
    let dev = std::env::var_os("COSMOS_SHELL_DEV").is_some();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let strs: Vec<&str> = args.iter().map(String::as_str).collect();
    match strs.as_slice() {
        [] if dev => run_dev(),
        [] => RelmApp::new(APP_ID).run::<Bar>(()),
        ["--dev"] => run_dev(),
        ["power"] => remote(POWER_ACTION),
        ["settings"] | ["quick-settings"] => remote(SETTINGS_ACTION),
        ["audio"] => remote(AUDIO_ACTION),
        ["network"] => remote(NETWORK_ACTION),
        ["bluetooth"] => remote(BLUETOOTH_ACTION),
        ["caffeine"] => remote(CAFFEINE_ACTION),
        ["nightlight"] => remote(NIGHTLIGHT_ACTION),
        ["record", "region"] => remote(RECORD_REGION_ACTION),
        ["record", "screen"] => remote(RECORD_SCREEN_ACTION),
        ["record", "stop"] => remote(RECORD_STOP_ACTION),
        other => {
            eprintln!(
                "unknown command {other:?}; usage: cosmos-shell [--dev | power | settings | audio | network | bluetooth | caffeine | nightlight | record region|screen|stop]"
            );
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
