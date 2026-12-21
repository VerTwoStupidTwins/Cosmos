//! cosmos-shell: the desktop shell in Rust (GTK4 + relm4 + gtk4-layer-shell). Spawns a top bar on every
//! connected monitor with that output's niri workspaces & focused window title, media readout, clickable center
//! clock (Command Station + Homelab dashboard), contextual badges (recorder, privacy, caffeine, night light, pen
//! battery, tablet controls), system tray (on the primary bar), upper-right drives & Quick Settings status
//! cluster, battery, swaync notifications, power menu, app launcher, wallpaper picker, clipboard history,
//! screenshot annotator, keyboard backlight, and 2-in-1 tablet/pen helpers.
//!
//! Styling is CSS, reloaded whenever its files change, so looks can be tuned without a rebuild:
//! - style.css, built in, or the file named by $COSMOS_SHELL_STYLE (point it at the repo copy while working on it);
//! - $XDG_STATE_HOME/theme/cosmos-shell.css, the wallpaper's colours as Material 3 role names (theme.nix);
//! - $XDG_CONFIG_HOME/cosmos-shell/style.css, if it exists, for local overrides.
//!
//! Pass `--dev` (or set $COSMOS_SHELL_DEV) to run a non-unique instance alongside the running systemd bar.

mod activity;
mod backends;
mod clipboard;
mod dashboard;
mod drives;
mod kbdlight;
mod launcher;
mod media;
mod niri;
mod notifications;
mod pen;
mod power;
mod quick_settings;
mod recorder;
mod screenshots;
mod status;
mod style;
mod tablet;
mod telemetry;
mod toggles;
mod tray;
mod wallpaper;

use std::collections::HashMap;
use std::time::Duration;

use gtk4_layer_shell::{Edge, Layer, LayerShell};
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, gio, glib};
use relm4::{Component, ComponentController, ComponentParts, ComponentSender, Controller, RelmApp};

use crate::activity::{Activity, ActivityUpdate};
use crate::clipboard::{Clipboard, ClipboardMsg};
use crate::dashboard::{DashTab, Dashboard, DashboardMsg};
use crate::drives::{DrivesMsg, DrivesPanel};
use crate::kbdlight::{KbdLight, KbdLightAction};
use crate::launcher::{Launcher, LauncherMsg};
use crate::media::{MediaMsg, MediaOutput, MediaPanel};
use crate::niri::{NiriEvent, NiriView};
use crate::pen::{PenMenu, PenMsg, PenOutput};
use crate::power::{PowerMenu, PowerMsg};
use crate::quick_settings::{Page as QsPage, QuickSettings, QuickSettingsMsg, QuickSettingsOutput};
use crate::recorder::{Mode as RecMode, RecState, Recorder};
use crate::status::{Bluetooth, Network, Status, StatusUpdate};
use crate::tablet::{TabletAction, TabletManager};
use crate::toggles::{Caffeine, NightLight};
use crate::wallpaper::{WallpaperMsg, WallpaperPicker};

#[derive(Debug)]
enum Msg {
    Niri(NiriEvent),
    Notifications { count: u32, dnd: bool },
    Status(StatusUpdate),
    Activity(ActivityUpdate),
    Rec(RecState),
    KbdLightInit(u8),
    KbdLight(KbdLightAction),
    TabletSwitch(bool),
    Tablet(TabletAction),
    PenGarage(bool),
    PenMenu,
    PenNote,
    PenVisible(bool),
    ThemeChanged,
    Tick,
    MonitorsChanged,
    PowerMenu,
    QuickSettings(QsPage),
    Launcher,
    Wallpaper,
    Clipboard,
    Drives,
    MediaPanel,
    Dashboard(DashTab),
    MediaPicked(String),
    ToggleCaffeine,
    ToggleNightLight,
    ToggleDnd,
    RecordToggle(RecMode),
    RecordStop,
    MediaPlayPause,
    MediaStop,
    MediaStep(bool),
}

struct Bar {
    niri: NiriView,
    date: String,
    time: String,
    count: u32,
    dnd: bool,
    status: Status,
    activity: Activity,
    picked_player: Option<String>,
    rec_state: RecState,
    caffeine: Caffeine,
    night_light: NightLight,
    recorder: Recorder,
    kbdlight: KbdLight,
    tablet: TabletManager,
    pen: Controller<PenMenu>,
    qs: Controller<QuickSettings>,
    power: Controller<PowerMenu>,
    launcher: Controller<Launcher>,
    wallpaper: Controller<WallpaperPicker>,
    clipboard: Controller<Clipboard>,
    drives: Controller<DrivesPanel>,
    media: Controller<MediaPanel>,
    dashboard: Controller<Dashboard>,
}

/// One monitor's top bar window and its widgets.
struct BarSurface {
    window: gtk::Window,
    monitor: Option<gdk::Monitor>,
    /// Connector name (e.g. eDP-1, DP-1) used to filter niri workspaces for this output.
    output: Option<String>,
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
    tablet_rot: gtk::Button,
    tablet_rot_icon: gtk::Label,
    tablet_kbd: gtk::Button,
    tray_box: gtk::Box,
    notifications: gtk::Button,
    bell: gtk::Label,
    count: gtk::Label,
    controls: gtk::Button,
    volume: gtk::Box,
    volume_icon: gtk::Label,
    brightness: gtk::Box,
    network: gtk::Box,
    network_icon: gtk::Label,
    bluetooth: gtk::Box,
    bluetooth_icon: gtk::Label,
    battery: gtk::Box,
    battery_icon: gtk::Label,
    battery_label: gtk::Label,
}

impl BarSurface {
    fn build(
        window: gtk::Window,
        monitor: Option<gdk::Monitor>,
        sender: &ComponentSender<Bar>,
    ) -> Self {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-shell"));
        window.set_layer(Layer::Top);
        for edge in [Edge::Top, Edge::Left, Edge::Right] {
            window.set_anchor(edge, true);
        }
        window.auto_exclusive_zone_enable();
        if let Some(m) = &monitor {
            window.set_monitor(Some(m));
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
        on_scroll(&workspaces, niri::focus_workspace_delta);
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
        let s = sender.clone();
        media.connect_clicked(move |_| s.input(Msg::MediaPanel));
        let s = sender.clone();
        on_right_click_cb(&media, move || s.input(Msg::MediaPlayPause));
        let s = sender.clone();
        on_scroll_cb(&media, move |up| s.input(Msg::MediaStep(up)));

        start_area.append(&start);
        start_area.append(&media);

        // ---- Center: clickable clock island (left-click: Command Station, right-click: Homelab) ----
        let clock = gtk::Button::builder()
            .valign(gtk::Align::Center)
            .css_classes(["clock"])
            .tooltip_text(if telemetry::lab_command_path().is_some() {
                "Click: Command Station · Right-click: Homelab"
            } else {
                "Click: Command Station"
            })
            .build();
        let clock_box = gtk::Box::builder()
            .spacing(8)
            .valign(gtk::Align::Center)
            .build();
        let clock_date = gtk::Label::builder().css_classes(["clock-date"]).build();
        let clock_time = gtk::Label::builder().css_classes(["clock-time"]).build();
        clock_box.append(&clock_date);
        clock_box.append(&clock_time);
        clock.set_child(Some(&clock_box));
        let s = sender.clone();
        clock.connect_clicked(move |_| s.input(Msg::Dashboard(DashTab::System)));
        let s = sender.clone();
        on_right_click_cb(&clock, move || s.input(Msg::Dashboard(DashTab::Homelab)));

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
        let s = sender.clone();
        pen.connect_clicked(move |_| s.input(Msg::PenMenu));

        let (tablet_rot, tablet_rot_icon) =
            ctrl_button("screen_rotation", &["badge", "tablet-ctrl"]);
        tablet_rot.set_visible(false);
        tablet_rot.set_tooltip_text(Some("Auto-rotate · click to lock rotation"));
        let s = sender.clone();
        tablet_rot.connect_clicked(move |_| s.input(Msg::Tablet(TabletAction::RotationLock)));

        let (tablet_kbd, _) = ctrl_button("keyboard", &["badge", "tablet-ctrl"]);
        tablet_kbd.set_visible(false);
        tablet_kbd.set_tooltip_text(Some("Toggle on-screen keyboard"));
        let s = sender.clone();
        tablet_kbd.connect_clicked(move |_| s.input(Msg::Tablet(TabletAction::Keyboard)));

        badges.append(&rec);
        badges.append(&privacy);
        badges.append(&caffeine);
        badges.append(&night_light);
        badges.append(&pen);
        badges.append(&tablet_rot);
        badges.append(&tablet_kbd);

        let tray_box = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .css_classes(["tray"])
            .visible(false)
            .build();

        let end = gtk::Box::builder().spacing(6).css_classes(["end"]).build();

        let drives = gtk::Button::builder()
            .css_classes(["pill", "drives-pill"])
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        let drives_box = gtk::Box::builder()
            .spacing(4)
            .valign(gtk::Align::Center)
            .build();
        let drives_icon = symbol("usb");
        let drives_label = gtk::Label::builder().visible(false).build();
        drives_box.append(&drives_icon);
        drives_box.append(&drives_label);
        drives.set_child(Some(&drives_box));
        let s = sender.clone();
        drives.connect_clicked(move |_| s.input(Msg::Drives));

        let controls = gtk::Button::builder()
            .css_classes(["pill", "qs-cluster"])
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        let controls_box = gtk::Box::builder()
            .spacing(8)
            .valign(gtk::Align::Center)
            .build();
        let s = sender.clone();
        controls.connect_clicked(move |_| s.input(Msg::QuickSettings(QsPage::Home)));

        let (volume, volume_icon) = status_slot("volume_up");
        on_right_click(&volume, status::toggle_mute);
        on_scroll(&volume, status::volume_step);

        let (brightness, _) = status_slot("light_mode");
        on_scroll(&brightness, status::brightness_step);

        let (network, network_icon) = status_slot("wifi");
        let (bluetooth, bluetooth_icon) = status_slot("bluetooth");

        controls_box.append(&volume);
        controls_box.append(&brightness);
        controls_box.append(&network);
        controls_box.append(&bluetooth);
        controls.set_child(Some(&controls_box));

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

        end.append(&drives);
        end.append(&controls);
        end.append(&battery);
        end.append(&notifications);
        end.append(&power);

        end_area.append(&badges);
        end_area.append(&tray_box);
        end_area.append(&end);

        bar.set_start_widget(Some(&start_area));
        bar.set_center_widget(Some(&clock));
        bar.set_end_widget(Some(&end_area));
        window.set_child(Some(&bar));

        let output = monitor
            .as_ref()
            .and_then(|m| m.connector())
            .map(|c| c.to_string());

        BarSurface {
            window,
            monitor,
            output,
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
            tablet_rot,
            tablet_rot_icon,
            tablet_kbd,
            tray_box,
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
        }
    }
}

struct Widgets {
    primary: BarSurface,
    /// Additional bars created automatically for secondary connected monitors.
    extras: Vec<BarSurface>,
}

impl Widgets {
    fn all_surfaces_mut(&mut self) -> impl Iterator<Item = &mut BarSurface> {
        std::iter::once(&mut self.primary).chain(self.extras.iter_mut())
    }

    fn all_surfaces(&self) -> impl Iterator<Item = &BarSurface> {
        std::iter::once(&self.primary).chain(self.extras.iter())
    }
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
        let monitors = connected_monitors();
        let primary_monitor = monitors.first().cloned();

        if let Some(display) = &display {
            let list = display.monitors();
            let s = sender.input_sender().clone();
            list.connect_items_changed(move |_, _, _, _| s.emit(Msg::MonitorsChanged));
            // Keep the ListModel alive so the signal keeps firing on monitor hotplug.
            std::mem::forget(list);
        }

        let s = sender.input_sender().clone();
        style::load(move || s.emit(Msg::ThemeChanged));

        let primary = BarSurface::build(window, primary_monitor, &sender);
        let mut extras = Vec::new();
        for mon in monitors.into_iter().skip(1) {
            let win = gtk::Window::builder().css_classes(["cosmos-bar"]).build();
            let surface = BarSurface::build(win, Some(mon), &sender);
            surface.window.present();
            extras.push(surface);
        }

        // Start background watchers and mount the system tray host on the primary bar.
        niri::follow(sender.input_sender().clone(), Msg::Niri);
        notifications::follow(sender.input_sender().clone(), |count, dnd| {
            Msg::Notifications { count, dnd }
        });
        status::follow(sender.input_sender().clone(), Msg::Status);
        activity::follow(sender.input_sender().clone(), Msg::Activity);
        KbdLight::probe(sender.input_sender().clone(), Msg::KbdLightInit);
        TabletManager::follow(sender.input_sender().clone(), Msg::TabletSwitch);
        PenMenu::watch_garage(sender.input_sender().clone(), Msg::PenGarage);
        tray::mount(&primary.tray_box);

        let tick = sender.input_sender().clone();
        glib::timeout_add_local(Duration::from_secs(1), move || {
            tick.emit(Msg::Tick);
            glib::ControlFlow::Continue
        });

        // Remote GApplication actions (`cosmos-shell power | launcher | wallpaper | clipboard | ...`).
        register_action(POWER_ACTION, &sender, || Msg::PowerMenu);
        register_action(LAUNCHER_ACTION, &sender, || Msg::Launcher);
        register_action(WALLPAPER_ACTION, &sender, || Msg::Wallpaper);
        register_action(CLIPBOARD_ACTION, &sender, || Msg::Clipboard);
        register_action(DRIVES_ACTION, &sender, || Msg::Drives);
        register_action(MEDIA_ACTION, &sender, || Msg::MediaPanel);
        register_action(MEDIA_PLAY_PAUSE_ACTION, &sender, || Msg::MediaPlayPause);
        register_action(MEDIA_STOP_ACTION, &sender, || Msg::MediaStop);
        register_action(MEDIA_NEXT_ACTION, &sender, || Msg::MediaStep(false));
        register_action(MEDIA_PREV_ACTION, &sender, || Msg::MediaStep(true));
        register_action(STATION_ACTION, &sender, || Msg::Dashboard(DashTab::System));
        register_action(LAB_ACTION, &sender, || Msg::Dashboard(DashTab::Homelab));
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
        register_action(KBDLIGHT_UP_ACTION, &sender, || {
            Msg::KbdLight(KbdLightAction::Up)
        });
        register_action(KBDLIGHT_DOWN_ACTION, &sender, || {
            Msg::KbdLight(KbdLightAction::Down)
        });
        register_action(KBDLIGHT_IDLE_ON_ACTION, &sender, || {
            Msg::KbdLight(KbdLightAction::IdleOn)
        });
        register_action(KBDLIGHT_IDLE_OFF_ACTION, &sender, || {
            Msg::KbdLight(KbdLightAction::IdleOff)
        });
        register_action(PEN_MENU_ACTION, &sender, || Msg::PenMenu);
        register_action(PEN_NOTE_ACTION, &sender, || Msg::PenNote);
        register_action(TABLET_TOGGLE_ACTION, &sender, || {
            Msg::Tablet(TabletAction::Toggle)
        });
        register_action(TABLET_ROTATION_ACTION, &sender, || {
            Msg::Tablet(TabletAction::RotationLock)
        });
        register_action(TABLET_KEYBOARD_ACTION, &sender, || {
            Msg::Tablet(TabletAction::Keyboard)
        });

        let night_light_mgr = NightLight::restore();
        let recorder = Recorder::new(sender.input_sender().clone(), Msg::Rec);
        let tablet = TabletManager::new(sender.input_sender().clone(), Msg::Tablet);
        let pen = PenMenu::builder()
            .launch(())
            .forward(sender.input_sender(), |out| match out {
                PenOutput::VisibleChanged(open) => Msg::PenVisible(open),
            });
        let qs =
            QuickSettings::builder()
                .launch(())
                .forward(sender.input_sender(), |out| match out {
                    QuickSettingsOutput::Caffeine => Msg::ToggleCaffeine,
                    QuickSettingsOutput::NightLight => Msg::ToggleNightLight,
                    QuickSettingsOutput::Dnd => Msg::ToggleDnd,
                    QuickSettingsOutput::Record => Msg::RecordToggle(RecMode::Region),
                });

        let media =
            MediaPanel::builder()
                .launch(())
                .forward(sender.input_sender(), |out| match out {
                    MediaOutput::Picked(bus) => Msg::MediaPicked(bus),
                });

        let mut model = Bar {
            niri: NiriView::default(),
            date: String::new(),
            time: String::new(),
            count: 0,
            dnd: false,
            status: Status::default(),
            activity: Activity::default(),
            picked_player: None,
            rec_state: RecState::Idle,
            caffeine: Caffeine::default(),
            night_light: night_light_mgr,
            recorder,
            kbdlight: KbdLight::default(),
            tablet,
            pen,
            qs,
            power: PowerMenu::builder().launch(()).detach(),
            launcher: Launcher::builder().launch(()).detach(),
            wallpaper: WallpaperPicker::builder().launch(()).detach(),
            clipboard: Clipboard::builder().launch(()).detach(),
            drives: DrivesPanel::builder().launch(()).detach(),
            media,
            dashboard: Dashboard::builder().launch(()).detach(),
        };
        let mut widgets = Widgets { primary, extras };
        model.draw_clock(&widgets, true);
        model.draw_badges(&widgets);
        model.draw_notifications(&widgets);
        model.draw_status(&widgets);
        model.draw_media(&widgets);
        model.draw_niri(&mut widgets);
        model.sync_qs();
        widgets.primary.window.present();
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        widgets: &mut Widgets,
        msg: Msg,
        sender: ComponentSender<Self>,
        _: &Self::Root,
    ) {
        match msg {
            Msg::Niri(NiriEvent::View(view)) => {
                self.niri = view;
                self.draw_niri(widgets);
            }
            Msg::Niri(NiriEvent::Screenshot(path)) => screenshots::announce(path),
            Msg::Notifications { count, dnd } => {
                (self.count, self.dnd) = (count, dnd);
                self.draw_notifications(widgets);
                self.sync_qs();
            }
            Msg::Status(update) => {
                self.status.apply(update);
                self.draw_status(widgets);
                self.draw_badges(widgets);
                self.pen.emit(PenMsg::SetBattery(self.status.pen));
                self.sync_qs();
            }
            Msg::Activity(update) => {
                let drives_changed = matches!(update, ActivityUpdate::Drives(_));
                let media_changed = matches!(update, ActivityUpdate::Media(_));
                self.activity.apply(update);
                if media_changed {
                    if let Some(bus) = self.picked_player.as_deref()
                        && !self.activity.players.iter().any(|p| p.bus_name == bus)
                    {
                        self.picked_player = None;
                    }
                    self.sync_media();
                }
                self.draw_media(widgets);
                self.draw_badges(widgets);
                if drives_changed {
                    self.drives.emit(DrivesMsg::ExternalChange);
                }
            }
            Msg::Rec(state) => {
                self.rec_state = state;
                self.draw_badges(widgets);
                self.sync_qs();
            }
            Msg::KbdLightInit(level) => self.kbdlight.set_available(level),
            Msg::KbdLight(action) => self.kbdlight.handle(action),
            Msg::TabletSwitch(active) => {
                if self.tablet.set_active(active) {
                    self.kbdlight.set_tablet(active);
                    self.draw_badges(widgets);
                }
            }
            Msg::Tablet(action) => {
                if self.tablet.handle(action) {
                    self.kbdlight.set_tablet(self.tablet.is_active());
                    self.draw_badges(widgets);
                }
            }
            Msg::PenGarage(out) => self.pen.emit(PenMsg::GarageChanged(out)),
            Msg::PenMenu => self.pen.emit(PenMsg::Toggle),
            Msg::PenNote => pen::open_note(),
            Msg::PenVisible(open) => self.tablet.set_pen_menu_open(open),
            Msg::ThemeChanged => {
                self.tablet.on_theme_changed();
                self.dashboard.emit(DashboardMsg::ThemeChanged);
            }
            Msg::Tick => self.draw_clock(widgets, false),
            Msg::MonitorsChanged => self.sync_monitors(widgets, &sender),
            Msg::PowerMenu => {
                self.qs.emit(QuickSettingsMsg::Close);
                self.launcher.emit(LauncherMsg::Close);
                self.wallpaper.emit(WallpaperMsg::Close);
                self.clipboard.emit(ClipboardMsg::Close);
                self.drives.emit(DrivesMsg::Close);
                self.media.emit(MediaMsg::Close);
                self.dashboard.emit(DashboardMsg::Close);
                self.pen.emit(PenMsg::Close);
                self.power.emit(PowerMsg::Toggle);
            }
            Msg::QuickSettings(page) => {
                self.power.emit(PowerMsg::Close);
                self.launcher.emit(LauncherMsg::Close);
                self.wallpaper.emit(WallpaperMsg::Close);
                self.clipboard.emit(ClipboardMsg::Close);
                self.drives.emit(DrivesMsg::Close);
                self.media.emit(MediaMsg::Close);
                self.dashboard.emit(DashboardMsg::Close);
                self.pen.emit(PenMsg::Close);
                self.qs.emit(QuickSettingsMsg::TogglePage(page));
            }
            Msg::Launcher => {
                self.power.emit(PowerMsg::Close);
                self.qs.emit(QuickSettingsMsg::Close);
                self.wallpaper.emit(WallpaperMsg::Close);
                self.clipboard.emit(ClipboardMsg::Close);
                self.drives.emit(DrivesMsg::Close);
                self.media.emit(MediaMsg::Close);
                self.dashboard.emit(DashboardMsg::Close);
                self.pen.emit(PenMsg::Close);
                self.launcher.emit(LauncherMsg::Toggle);
            }
            Msg::Wallpaper => {
                self.power.emit(PowerMsg::Close);
                self.qs.emit(QuickSettingsMsg::Close);
                self.launcher.emit(LauncherMsg::Close);
                self.clipboard.emit(ClipboardMsg::Close);
                self.drives.emit(DrivesMsg::Close);
                self.media.emit(MediaMsg::Close);
                self.dashboard.emit(DashboardMsg::Close);
                self.pen.emit(PenMsg::Close);
                self.wallpaper.emit(WallpaperMsg::Toggle);
            }
            Msg::Clipboard => {
                self.power.emit(PowerMsg::Close);
                self.qs.emit(QuickSettingsMsg::Close);
                self.launcher.emit(LauncherMsg::Close);
                self.wallpaper.emit(WallpaperMsg::Close);
                self.drives.emit(DrivesMsg::Close);
                self.media.emit(MediaMsg::Close);
                self.dashboard.emit(DashboardMsg::Close);
                self.pen.emit(PenMsg::Close);
                self.clipboard.emit(ClipboardMsg::Toggle);
            }
            Msg::Drives => {
                self.power.emit(PowerMsg::Close);
                self.qs.emit(QuickSettingsMsg::Close);
                self.launcher.emit(LauncherMsg::Close);
                self.wallpaper.emit(WallpaperMsg::Close);
                self.clipboard.emit(ClipboardMsg::Close);
                self.media.emit(MediaMsg::Close);
                self.dashboard.emit(DashboardMsg::Close);
                self.pen.emit(PenMsg::Close);
                self.drives.emit(DrivesMsg::Toggle);
            }
            Msg::MediaPanel => {
                self.power.emit(PowerMsg::Close);
                self.qs.emit(QuickSettingsMsg::Close);
                self.launcher.emit(LauncherMsg::Close);
                self.wallpaper.emit(WallpaperMsg::Close);
                self.clipboard.emit(ClipboardMsg::Close);
                self.drives.emit(DrivesMsg::Close);
                self.dashboard.emit(DashboardMsg::Close);
                self.pen.emit(PenMsg::Close);
                self.media.emit(MediaMsg::Toggle);
            }
            Msg::Dashboard(tab) => {
                self.power.emit(PowerMsg::Close);
                self.qs.emit(QuickSettingsMsg::Close);
                self.launcher.emit(LauncherMsg::Close);
                self.wallpaper.emit(WallpaperMsg::Close);
                self.clipboard.emit(ClipboardMsg::Close);
                self.drives.emit(DrivesMsg::Close);
                self.media.emit(MediaMsg::Close);
                self.pen.emit(PenMsg::Close);
                self.dashboard.emit(DashboardMsg::ToggleTab(tab));
            }
            Msg::MediaPicked(bus) => {
                self.picked_player = Some(bus);
                self.draw_media(widgets);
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
            Msg::ToggleDnd => notifications::toggle_dnd(),
            Msg::RecordToggle(mode) => self.recorder.toggle(mode),
            Msg::RecordStop => self.recorder.stop(),
            Msg::MediaPlayPause => {
                if let Some(m) = self.activity.active_media(self.picked_player.as_deref()) {
                    activity::media_call(&m.bus_name, "PlayPause");
                } else {
                    spawn_detached(&["playerctl", "play-pause"]);
                }
            }
            Msg::MediaStop => {
                if let Some(m) = self.activity.active_media(self.picked_player.as_deref()) {
                    activity::media_call(&m.bus_name, "Stop");
                } else {
                    spawn_detached(&["playerctl", "stop"]);
                }
            }
            Msg::MediaStep(up) => {
                if let Some(m) = self.activity.active_media(self.picked_player.as_deref()) {
                    activity::media_call(&m.bus_name, if up { "Previous" } else { "Next" });
                } else {
                    spawn_detached(&["playerctl", if up { "previous" } else { "next" }]);
                }
            }
        }
    }
}

impl Bar {
    fn sync_media(&self) {
        self.media.emit(MediaMsg::Sync {
            players: self.activity.players.clone(),
            picked: self.picked_player.clone(),
        });
    }

    fn sync_qs(&self) {
        self.qs.emit(QuickSettingsMsg::Sync {
            status: self.status.clone(),
            caffeine: self.caffeine.is_active(),
            night_light: self.night_light.is_active(),
            dnd: self.dnd,
            recording: matches!(self.rec_state, RecState::Recording { .. }),
        });
    }

    /// Reconciles bar windows across all connected monitors on hotplug/unplug.
    fn sync_monitors(&mut self, widgets: &mut Widgets, sender: &ComponentSender<Self>) {
        let monitors = connected_monitors();
        let primary_still_present = widgets
            .primary
            .monitor
            .as_ref()
            .is_some_and(|cur| monitors.iter().any(|m| m == cur));
        let next_primary = if primary_still_present {
            widgets.primary.monitor.clone()
        } else {
            monitors.first().cloned()
        };
        let next_output = next_primary
            .as_ref()
            .and_then(|m| m.connector())
            .map(|c| c.to_string());
        if next_primary != widgets.primary.monitor || next_output != widgets.primary.output {
            widgets.primary.window.set_monitor(next_primary.as_ref());
            widgets.primary.monitor = next_primary.clone();
            widgets.primary.output = next_output;
        }

        let secondary_monitors: Vec<gdk::Monitor> = monitors
            .into_iter()
            .filter(|m| next_primary.as_ref() != Some(m))
            .collect();

        // Close bars whose monitor disappeared.
        widgets.extras.retain(|bar| {
            let keep = bar
                .monitor
                .as_ref()
                .is_some_and(|m| secondary_monitors.iter().any(|s| s == m));
            if !keep {
                bar.window.close();
            }
            keep
        });

        // Open bars for newly connected secondary monitors.
        let mut added = false;
        for mon in secondary_monitors {
            let exists = widgets
                .extras
                .iter()
                .any(|bar| bar.monitor.as_ref() == Some(&mon));
            if !exists {
                let win = gtk::Window::builder().css_classes(["cosmos-bar"]).build();
                let surface = BarSurface::build(win, Some(mon), sender);
                surface.window.present();
                widgets.extras.push(surface);
                added = true;
            }
        }

        if added {
            self.draw_clock(widgets, true);
            self.draw_media(widgets);
            self.draw_badges(widgets);
            self.draw_notifications(widgets);
            self.draw_status(widgets);
        }
        self.draw_niri(widgets);
    }

    fn draw_niri(&self, widgets: &mut Widgets) {
        let has_title = !self.niri.title.is_empty();
        for w in widgets.all_surfaces_mut() {
            let desired = self.niri.workspaces_on(w.output.as_deref());
            let desired_ids: Vec<u64> = desired.iter().map(|ws| ws.id).collect();

            if w.ws_order != desired_ids {
                w.ws_buttons.retain(|id, btn| {
                    let keep = desired_ids.contains(id);
                    if !keep {
                        w.workspaces.remove(btn);
                    }
                    keep
                });

                let mut prev: Option<gtk::Button> = None;
                for ws in &desired {
                    let id = ws.id;
                    let btn = w
                        .ws_buttons
                        .entry(id)
                        .or_insert_with(|| {
                            let pill = gtk::Button::builder()
                                .css_classes(["ws"])
                                .valign(gtk::Align::Center)
                                .build();
                            pill.connect_clicked(move |_| niri::focus_workspace(id));
                            w.workspaces.append(&pill);
                            pill
                        })
                        .clone();
                    w.workspaces.reorder_child_after(&btn, prev.as_ref());
                    prev = Some(btn);
                }
                w.ws_order = desired_ids;
            }

            for ws in desired {
                if let Some(pill) = w.ws_buttons.get(&ws.id) {
                    set_class(pill, "focused", ws.focused);
                    set_class(pill, "active", !ws.focused && ws.active);
                    set_class(pill, "urgent", ws.urgent);
                    set_class(pill, "occupied", ws.occupied);
                    pill.set_tooltip_text(Some(&ws.label));
                }
            }

            w.title.set_label(&self.niri.title);
            w.title.set_visible(has_title);
            set_class(&w.start, "has-title", has_title);
        }
    }

    fn draw_media(&self, widgets: &Widgets) {
        let active = self.activity.active_media(self.picked_player.as_deref());
        for w in widgets.all_surfaces() {
            match active {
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
    }

    fn draw_badges(&self, widgets: &Widgets) {
        let p = &self.activity.privacy;
        let has_mic = !p.mic.is_empty();
        let has_cam = !p.camera.is_empty();
        let has_scr = !p.screen.is_empty();
        let priv_on = has_mic || has_cam || has_scr;
        let priv_tip = if priv_on {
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
            Some(lines.join("\n"))
        } else {
            None
        };

        let caf_on = self.caffeine.is_active();
        let nl_on = self.night_light.is_active();
        let d = &self.activity.drives;
        let drv_on = d.total > 0;
        let drv_tip = if drv_on {
            Some(if d.mounted > 0 {
                format!("Drives ({} mounted): {}", d.mounted, d.names.join(", "))
            } else {
                format!("Drives: {}", d.names.join(", "))
            })
        } else {
            None
        };
        let pen_on = self.status.pen.is_some();

        for w in widgets.all_surfaces() {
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

            w.privacy.set_visible(priv_on);
            w.privacy_mic.set_visible(has_mic);
            w.privacy_cam.set_visible(has_cam);
            w.privacy_scr.set_visible(has_scr);
            if let Some(tip) = &priv_tip {
                w.privacy.set_tooltip_text(Some(tip));
            }

            w.caffeine.set_visible(caf_on);
            w.night_light.set_visible(nl_on);

            w.drives.set_visible(drv_on);
            if drv_on {
                w.drives_label.set_visible(d.total > 1);
                w.drives_label.set_label(&d.total.to_string());
                set_class(&w.drives, "mounted", d.mounted > 0);
                if let Some(tip) = &drv_tip {
                    w.drives.set_tooltip_text(Some(tip));
                }
            }

            w.pen.set_visible(pen_on);
            if let Some(pct) = self.status.pen {
                w.pen_label.set_label(&format!("{pct}%"));
                set_class(&w.pen, "low", pct <= 15);
                w.pen
                    .set_tooltip_text(Some(&format!("Stylus {pct}% · click for pen menu")));
            }

            let tab_on = self.tablet.is_active();
            let rot_locked = self.tablet.is_rotation_locked();
            set_class(&w.window, "tablet", tab_on);
            w.tablet_rot.set_visible(tab_on);
            w.tablet_kbd.set_visible(tab_on);
            if tab_on {
                w.tablet_rot_icon.set_label(if rot_locked {
                    "screen_lock_rotation"
                } else {
                    "screen_rotation"
                });
                set_class(&w.tablet_rot, "locked", rot_locked);
                w.tablet_rot.set_tooltip_text(Some(if rot_locked {
                    "Rotation locked · click to unlock"
                } else {
                    "Auto-rotate · click to lock rotation"
                }));
            }

            w.badges
                .set_visible(rec_on || priv_on || caf_on || nl_on || pen_on || tab_on);
        }
    }

    fn draw_notifications(&self, widgets: &Widgets) {
        let bell_icon = if self.dnd {
            "notifications_off"
        } else {
            "notifications"
        };
        let count_str = self.count.to_string();
        for w in widgets.all_surfaces() {
            w.bell.set_label(bell_icon);
            w.count.set_label(&count_str);
            w.count.set_visible(self.count > 0);
            set_class(&w.notifications, "has-unread", self.count > 0 && !self.dnd);
            set_class(&w.notifications, "dnd", self.dnd);
        }
    }

    fn draw_status(&self, widgets: &Widgets) {
        let s = &self.status;
        let any_control = s.volume.is_some()
            || s.brightness.is_some()
            || s.network != Network::Missing
            || s.bluetooth != Bluetooth::Missing;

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

        let (bt_icon, bt_tip) = match &s.bluetooth {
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

        for w in widgets.all_surfaces() {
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
            w.network_icon.set_label(net_icon);
            w.network.set_tooltip_text(Some(&net_tip));
            set_class(&w.network, "muted", net_off);
            set_class(&w.network, "on", net_on);

            w.bluetooth.set_visible(s.bluetooth != Bluetooth::Missing);
            w.bluetooth_icon.set_label(bt_icon);
            w.bluetooth.set_tooltip_text(Some(&bt_tip));
            set_class(
                &w.bluetooth,
                "on",
                matches!(s.bluetooth, Bluetooth::Connected(_)),
            );

            w.controls.set_visible(any_control);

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
    }

    fn draw_clock(&mut self, widgets: &Widgets, force: bool) {
        let now = chrono::Local::now();
        let date = now.format("%a %-d %b").to_string();
        if force || date != self.date {
            for w in widgets.all_surfaces() {
                w.clock_date.set_label(&date);
            }
            self.date = date;
        }
        let time = now.format("%H:%M").to_string();
        if force || time != self.time {
            for w in widgets.all_surfaces() {
                w.clock_time.set_label(&time);
            }
            self.time = time;
        }
    }
}

fn connected_monitors() -> Vec<gdk::Monitor> {
    let Some(display) = gdk::Display::default() else {
        return Vec::new();
    };
    let list = display.monitors();
    (0..list.n_items())
        .filter_map(|i| list.item(i).and_downcast::<gdk::Monitor>())
        .collect()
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

/// An icon slot inside the unified Quick Settings cluster pill.
fn status_slot(icon: &str) -> (gtk::Box, gtk::Label) {
    let glyph = symbol(icon);
    let slot = gtk::Box::builder()
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .css_classes(["qs-slot"])
        .visible(false)
        .build();
    slot.append(&glyph);
    (slot, glyph)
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

/// Calls `on_outside` when the user presses outside `card` on a full-screen overlay `window`,
/// without stealing or cancelling button/slider events inside `card`.
pub fn on_click_outside(window: &gtk::Window, card: &gtk::Box, on_outside: impl Fn() + 'static) {
    let click = gtk::GestureClick::new();
    let win_ref = window.clone();
    let card_ref = card.clone();
    click.connect_pressed(move |_, _, x, y| {
        let inside = card_ref
            .compute_bounds(&win_ref)
            .is_some_and(|b| b.contains_point(&gtk::graphene::Point::new(x as f32, y as f32)));
        if !inside {
            on_outside();
        }
    });
    window.add_controller(click);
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
const LAUNCHER_ACTION: &str = "launcher";
const WALLPAPER_ACTION: &str = "wallpaper";
const CLIPBOARD_ACTION: &str = "clipboard";
const DRIVES_ACTION: &str = "drives";
const MEDIA_ACTION: &str = "media";
const MEDIA_PLAY_PAUSE_ACTION: &str = "media-play-pause";
const MEDIA_STOP_ACTION: &str = "media-stop";
const MEDIA_NEXT_ACTION: &str = "media-next";
const MEDIA_PREV_ACTION: &str = "media-prev";
const STATION_ACTION: &str = "station";
const LAB_ACTION: &str = "lab";
const SETTINGS_ACTION: &str = "quick-settings";
const AUDIO_ACTION: &str = "audio";
const NETWORK_ACTION: &str = "network";
const BLUETOOTH_ACTION: &str = "bluetooth";
const CAFFEINE_ACTION: &str = "caffeine";
const NIGHTLIGHT_ACTION: &str = "nightlight";
const RECORD_REGION_ACTION: &str = "record-region";
const RECORD_SCREEN_ACTION: &str = "record-screen";
const RECORD_STOP_ACTION: &str = "record-stop";
const KBDLIGHT_UP_ACTION: &str = "kbdlight-up";
const KBDLIGHT_DOWN_ACTION: &str = "kbdlight-down";
const KBDLIGHT_IDLE_ON_ACTION: &str = "kbdlight-idle-on";
const KBDLIGHT_IDLE_OFF_ACTION: &str = "kbdlight-idle-off";
const PEN_MENU_ACTION: &str = "pen-menu";
const PEN_NOTE_ACTION: &str = "pen-note";
const TABLET_TOGGLE_ACTION: &str = "tablet-toggle";
const TABLET_ROTATION_ACTION: &str = "tablet-rotation";
const TABLET_KEYBOARD_ACTION: &str = "tablet-keyboard";

fn main() {
    let dev = std::env::var_os("COSMOS_SHELL_DEV").is_some();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let strs: Vec<&str> = args.iter().map(String::as_str).collect();
    match strs.as_slice() {
        [] if dev => run_dev(),
        [] => RelmApp::new(APP_ID).run::<Bar>(()),
        ["--dev"] => run_dev(),
        ["power"] => remote(POWER_ACTION),
        ["launcher"] => remote(LAUNCHER_ACTION),
        ["wallpaper"] => remote(WALLPAPER_ACTION),
        ["clipboard"] => remote(CLIPBOARD_ACTION),
        ["drives"] => remote(DRIVES_ACTION),
        ["media"] => remote(MEDIA_ACTION),
        ["media", "play-pause"] => remote(MEDIA_PLAY_PAUSE_ACTION),
        ["media", "stop"] => remote(MEDIA_STOP_ACTION),
        ["media", "next"] => remote(MEDIA_NEXT_ACTION),
        ["media", "previous"] | ["media", "prev"] => remote(MEDIA_PREV_ACTION),
        ["station"] => remote(STATION_ACTION),
        ["lab"] | ["homelab"] => remote(LAB_ACTION),
        ["settings"] | ["quick-settings"] => remote(SETTINGS_ACTION),
        ["audio"] => remote(AUDIO_ACTION),
        ["network"] => remote(NETWORK_ACTION),
        ["bluetooth"] => remote(BLUETOOTH_ACTION),
        ["caffeine"] => remote(CAFFEINE_ACTION),
        ["nightlight"] => remote(NIGHTLIGHT_ACTION),
        ["record", "region"] => remote(RECORD_REGION_ACTION),
        ["record", "screen"] => remote(RECORD_SCREEN_ACTION),
        ["record", "stop"] => remote(RECORD_STOP_ACTION),
        ["kbdlight", "up"] => remote(KBDLIGHT_UP_ACTION),
        ["kbdlight", "down"] => remote(KBDLIGHT_DOWN_ACTION),
        ["kbdlight", "idle-on"] => remote(KBDLIGHT_IDLE_ON_ACTION),
        ["kbdlight", "idle-off"] => remote(KBDLIGHT_IDLE_OFF_ACTION),
        ["pen", "menu"] => remote(PEN_MENU_ACTION),
        ["pen", "note"] => remote(PEN_NOTE_ACTION),
        ["tablet", "toggle"] => remote(TABLET_TOGGLE_ACTION),
        ["tablet", "rotation"] => remote(TABLET_ROTATION_ACTION),
        ["tablet", "keyboard"] => remote(TABLET_KEYBOARD_ACTION),
        other => {
            eprintln!(
                "unknown command {other:?}; usage: cosmos-shell [--dev | power | launcher | wallpaper | clipboard | drives | media [play-pause|stop|next|previous] | station | lab | settings | audio | network | bluetooth | caffeine | nightlight | record region|screen|stop | kbdlight up|down|idle-on|idle-off | pen menu|note | tablet toggle|rotation|keyboard]"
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
