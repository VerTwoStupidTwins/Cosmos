//! Unified Material 3 Expressive Quick Settings panel anchored top-right below the bar:
//! - Home: Volume & Brightness sliders, plus 2x2 expressive toggle tiles (Wi-Fi, Bluetooth, Caffeine, Night Light).
//! - Audio subpage: Output/input device switchers, mic slider, per-app stream sliders, and `pwvucontrol` fallback.
//! - Network subpage: Wi-Fi toggle, scan, network list with inline password prompt, and `nm-connection-editor` fallback.
//! - Bluetooth subpage: Power toggle, scan, connected/paired/nearby devices with battery %, and `overskride` fallback.

use std::cell::Cell;
use std::rc::Rc;
use std::time::Duration;

use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, glib};
use relm4::{Component, ComponentParts, ComponentSender};

use crate::backends::{self, AudioSnapshot, BluetoothSnapshot, NetworkSnapshot};
use crate::status::{Bluetooth, Network, Status};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Page {
    Home,
    Audio,
    Network,
    Bluetooth,
}

#[derive(Debug)]
pub enum QuickSettingsMsg {
    /// Opens to `page`, switches to `page` if open on another page, or closes if already on `page`.
    TogglePage(Page),
    Navigate(Page),
    Close,
    Sync {
        status: Status,
        caffeine: bool,
        night_light: bool,
        dnd: bool,
        recording: bool,
    },
    AudioLoaded(AudioSnapshot),
    NetworkLoaded(NetworkSnapshot),
    BluetoothLoaded(BluetoothSnapshot),
    RefreshAudio,
    RefreshNetwork(bool),
    RefreshBluetooth,
    ToggleWifiPower,
    ToggleBtPower,
    ToggleBtScan,
    StartPassword(String),
    CancelPassword,
    SubmitPassword(String, String),
    ConnectWifi {
        ssid: String,
        saved: bool,
        secured: bool,
        in_use: bool,
    },
    ForgetWifi(String),
    BtAction {
        path: String,
        paired: bool,
        connected: bool,
    },
    BtForget(String),
    Notice(Option<String>),
    OpenGui(&'static str),
}

#[derive(Debug)]
pub enum QuickSettingsOutput {
    Caffeine,
    NightLight,
    Dnd,
    Record,
}

pub struct QuickSettings {
    open: bool,
    page: Page,
    status: Status,
    caffeine: bool,
    night_light: bool,
    dnd: bool,
    recording: bool,
    audio: AudioSnapshot,
    network: NetworkSnapshot,
    bluetooth: BluetoothSnapshot,
    /// SSID currently asking for an inline Wi-Fi password.
    password_ssid: Option<String>,
    /// Short status/error line on Network or Bluetooth subpages.
    notice: Option<String>,
    busy: bool,
    /// True if this panel started BlueZ discovery, so closing stops it automatically.
    started_bt_scan: bool,
    updating_sliders: Rc<Cell<bool>>,
}

pub struct QuickSettingsWidgets {
    card: gtk::Box,
    back_btn: gtk::Button,
    header_title: gtk::Label,
    scan_btn: gtk::Button,
    gui_btn: gtk::Button,
    gui_btn_label: gtk::Label,
    notice_label: gtk::Label,
    stack: gtk::Stack,
    // Home widgets
    vol_mute_btn: gtk::Button,
    vol_mute_icon: gtk::Label,
    vol_scale: gtk::Scale,
    vol_pct: gtk::Label,
    brt_row: gtk::Box,
    brt_scale: gtk::Scale,
    brt_pct: gtk::Label,
    wifi_tile: gtk::Box,
    wifi_tile_icon: gtk::Label,
    wifi_tile_sub: gtk::Label,
    bt_tile: gtk::Box,
    bt_tile_icon: gtk::Label,
    bt_tile_sub: gtk::Label,
    caf_tile: gtk::Button,
    caf_tile_sub: gtk::Label,
    nl_tile: gtk::Button,
    nl_tile_sub: gtk::Label,
    dnd_tile: gtk::Button,
    dnd_tile_sub: gtk::Label,
    rec_tile: gtk::Button,
    rec_tile_sub: gtk::Label,
    // Subpage containers
    audio_list: gtk::Box,
    net_list: gtk::Box,
    bt_list: gtk::Box,
    // Inline Wi-Fi password drawer
    pw_box: gtk::Box,
    pw_title: gtk::Label,
    pw_entry: gtk::PasswordEntry,
}

impl Component for QuickSettings {
    type CommandOutput = ();
    type Input = QuickSettingsMsg;
    type Output = QuickSettingsOutput;
    type Init = ();
    type Root = gtk::Window;
    type Widgets = QuickSettingsWidgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder().css_classes(["cosmos-qs"]).build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-qs"));
        window.set_layer(Layer::Overlay);
        for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
            window.set_anchor(edge, true);
        }
        window.set_exclusive_zone(-1);
        window.set_keyboard_mode(KeyboardMode::Exclusive);

        let updating_sliders = Rc::new(Cell::new(false));

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(14)
            .halign(gtk::Align::End)
            .valign(gtk::Align::Start)
            .margin_top(58)
            .margin_end(12)
            .width_request(384)
            .css_classes(["qs-card"])
            .build();

        // ---- Header ----
        let header = gtk::Box::builder()
            .spacing(8)
            .valign(gtk::Align::Center)
            .css_classes(["qs-header"])
            .build();

        let back_btn = icon_btn("arrow_back", &["qs-icon-btn"]);
        back_btn.set_visible(false);
        back_btn.set_tooltip_text(Some("Back"));
        let s = sender.clone();
        back_btn.connect_clicked(move |_| s.input(QuickSettingsMsg::Navigate(Page::Home)));

        let header_title = gtk::Label::builder()
            .label("Quick Settings")
            .css_classes(["qs-title"])
            .xalign(0.0)
            .hexpand(true)
            .build();

        let scan_btn = icon_btn("refresh", &["qs-icon-btn"]);
        scan_btn.set_visible(false);
        let s = sender.clone();
        scan_btn.connect_clicked(move |_| s.input(QuickSettingsMsg::ToggleBtScan));

        let gui_btn = gtk::Button::builder()
            .css_classes(["qs-pill-btn"])
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        let gui_inner = gtk::Box::builder()
            .spacing(5)
            .valign(gtk::Align::Center)
            .build();
        let gui_icon = sym("open_in_new");
        let gui_btn_label = gtk::Label::builder().css_classes(["qs-pill-label"]).build();
        gui_inner.append(&gui_icon);
        gui_inner.append(&gui_btn_label);
        gui_btn.set_child(Some(&gui_inner));

        header.append(&back_btn);
        header.append(&header_title);
        header.append(&scan_btn);
        header.append(&gui_btn);

        let notice_label = gtk::Label::builder()
            .css_classes(["qs-notice"])
            .xalign(0.0)
            .wrap(true)
            .visible(false)
            .build();

        // ---- Stack (Home | Audio | Network | Bluetooth) ----
        let stack = gtk::Stack::builder()
            .transition_type(gtk::StackTransitionType::SlideLeftRight)
            .transition_duration(200)
            .vhomogeneous(false)
            .build();

        // ---- Home page ----
        let home_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(12)
            .build();

        // Sliders card
        let sliders = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .css_classes(["qs-section"])
            .build();

        // Volume slider row
        let vol_row = gtk::Box::builder()
            .spacing(8)
            .valign(gtk::Align::Center)
            .build();
        let vol_mute_icon = sym("volume_up");
        let vol_mute_btn = gtk::Button::builder()
            .child(&vol_mute_icon)
            .css_classes(["qs-slider-btn"])
            .tooltip_text("Toggle mute")
            .build();
        let s = sender.clone();
        vol_mute_btn.connect_clicked(move |_| {
            let s = s.clone();
            backends::toggle_default_sink_mute(move || s.input(QuickSettingsMsg::RefreshAudio));
        });
        let vol_scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, 100.0, 1.0);
        vol_scale.set_draw_value(false);
        vol_scale.set_hexpand(true);
        vol_scale.add_css_class("qs-scale");
        let guard = updating_sliders.clone();
        vol_scale.connect_value_changed(move |sc| {
            if !guard.get() {
                backends::set_default_sink_volume(sc.value().round() as u32);
            }
        });
        let vol_pct = gtk::Label::builder()
            .label("0%")
            .width_chars(4)
            .xalign(1.0)
            .css_classes(["qs-pct"])
            .build();
        let vol_more = icon_btn("chevron_right", &["qs-chevron"]);
        vol_more.set_tooltip_text(Some("Audio devices & streams"));
        let s = sender.clone();
        vol_more.connect_clicked(move |_| s.input(QuickSettingsMsg::Navigate(Page::Audio)));
        vol_row.append(&vol_mute_btn);
        vol_row.append(&vol_scale);
        vol_row.append(&vol_pct);
        vol_row.append(&vol_more);

        // Brightness slider row
        let brt_row = gtk::Box::builder()
            .spacing(8)
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        let brt_icon_box = gtk::Box::builder()
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .css_classes(["qs-slider-static"])
            .build();
        let brt_glyph = sym("light_mode");
        brt_glyph.set_hexpand(true);
        brt_glyph.set_vexpand(true);
        brt_icon_box.append(&brt_glyph);
        let brt_scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 5.0, 100.0, 1.0);
        brt_scale.set_draw_value(false);
        brt_scale.set_hexpand(true);
        brt_scale.add_css_class("qs-scale");
        let guard = updating_sliders.clone();
        brt_scale.connect_value_changed(move |sc| {
            if !guard.get() {
                backends::set_brightness_percent(sc.value().round() as u32);
            }
        });
        let brt_pct = gtk::Label::builder()
            .label("50%")
            .width_chars(4)
            .xalign(1.0)
            .css_classes(["qs-pct"])
            .build();
        // Matches the 32px chevron on the volume row so both sliders end at the same right edge.
        let brt_spacer = gtk::Box::builder().width_request(32).build();
        brt_row.append(&brt_icon_box);
        brt_row.append(&brt_scale);
        brt_row.append(&brt_pct);
        brt_row.append(&brt_spacer);

        sliders.append(&vol_row);
        sliders.append(&brt_row);

        // 2x2 Expressive toggle tiles
        let grid = gtk::Grid::builder()
            .row_spacing(10)
            .column_spacing(10)
            .column_homogeneous(true)
            .build();

        let (wifi_tile, wifi_tile_icon, wifi_tile_sub) = build_split_tile(
            "wifi",
            "Wi-Fi",
            "Off",
            {
                let s = sender.clone();
                move || s.input(QuickSettingsMsg::ToggleWifiPower)
            },
            {
                let s = sender.clone();
                move || s.input(QuickSettingsMsg::Navigate(Page::Network))
            },
        );
        let (bt_tile, bt_tile_icon, bt_tile_sub) = build_split_tile(
            "bluetooth",
            "Bluetooth",
            "Off",
            {
                let s = sender.clone();
                move || s.input(QuickSettingsMsg::ToggleBtPower)
            },
            {
                let s = sender.clone();
                move || s.input(QuickSettingsMsg::Navigate(Page::Bluetooth))
            },
        );
        let (caf_tile, caf_tile_sub) = build_simple_tile("coffee", "Caffeine", "Off", {
            let s = sender.clone();
            move || {
                let _ = s.output(QuickSettingsOutput::Caffeine);
            }
        });
        let (nl_tile, nl_tile_sub) = build_simple_tile("bedtime", "Night Light", "Off", {
            let s = sender.clone();
            move || {
                let _ = s.output(QuickSettingsOutput::NightLight);
            }
        });
        let (dnd_tile, dnd_tile_sub) =
            build_simple_tile("notifications_off", "Do Not Disturb", "Off", {
                let s = sender.clone();
                move || {
                    let _ = s.output(QuickSettingsOutput::Dnd);
                }
            });
        let (rec_tile, rec_tile_sub) =
            build_simple_tile("radio_button_checked", "Record", "Region", {
                let s = sender.clone();
                move || {
                    s.input(QuickSettingsMsg::Close);
                    let _ = s.output(QuickSettingsOutput::Record);
                }
            });

        grid.attach(&wifi_tile, 0, 0, 1, 1);
        grid.attach(&bt_tile, 1, 0, 1, 1);
        grid.attach(&caf_tile, 0, 1, 1, 1);
        grid.attach(&nl_tile, 1, 1, 1, 1);
        grid.attach(&dnd_tile, 0, 2, 1, 1);
        grid.attach(&rec_tile, 1, 2, 1, 1);

        home_box.append(&sliders);
        home_box.append(&grid);
        stack.add_named(&home_box, Some("home"));

        // ---- Audio subpage ----
        let audio_list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .build();
        let audio_scroll = scrolled(&audio_list, 420);
        stack.add_named(&audio_scroll, Some("audio"));

        // ---- Network subpage ----
        let net_page = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .build();
        let pw_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(8)
            .css_classes(["qs-section", "qs-pw-box"])
            .visible(false)
            .build();
        let pw_title = gtk::Label::builder()
            .xalign(0.0)
            .css_classes(["qs-section-title"])
            .build();
        let pw_entry = gtk::PasswordEntry::builder()
            .show_peek_icon(true)
            .placeholder_text("Wi-Fi password")
            .css_classes(["qs-entry"])
            .build();
        let pw_actions = gtk::Box::builder()
            .spacing(8)
            .halign(gtk::Align::End)
            .build();
        let pw_cancel = gtk::Button::builder()
            .label("Cancel")
            .css_classes(["qs-pill-btn"])
            .build();
        let pw_connect = gtk::Button::builder()
            .label("Connect")
            .css_classes(["qs-pill-btn", "qs-primary-btn"])
            .build();
        let s = sender.clone();
        pw_cancel.connect_clicked(move |_| s.input(QuickSettingsMsg::CancelPassword));
        pw_actions.append(&pw_cancel);
        pw_actions.append(&pw_connect);
        pw_box.append(&pw_title);
        pw_box.append(&pw_entry);
        pw_box.append(&pw_actions);

        let net_list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .build();
        let net_scroll = scrolled(&net_list, 360);
        net_page.append(&pw_box);
        net_page.append(&net_scroll);
        stack.add_named(&net_page, Some("network"));

        // ---- Bluetooth subpage ----
        let bt_list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .build();
        let bt_scroll = scrolled(&bt_list, 400);
        stack.add_named(&bt_scroll, Some("bluetooth"));

        card.append(&header);
        card.append(&notice_label);
        card.append(&stack);
        window.set_child(Some(&card));

        // GUI fallback button clicks route based on current page (handled via click handler below).
        let s = sender.clone();
        let gui_label_ref = gui_btn_label.clone();
        gui_btn.connect_clicked(move |_| {
            let prog = match gui_label_ref.label().as_str() {
                "Mixer" => "pwvucontrol",
                "Editor" => "nm-connection-editor",
                "Overskride" => "overskride",
                _ => return,
            };
            s.input(QuickSettingsMsg::OpenGui(prog));
        });

        // Password submit via Enter or Connect button.
        let entry_ref = pw_entry.clone();
        let title_ref = pw_title.clone();
        let s = sender.clone();
        pw_connect.connect_clicked(move |_| {
            let ssid = title_ref.widget_name().to_string();
            let pw = entry_ref.text().to_string();
            if !ssid.is_empty() && !pw.is_empty() {
                s.input(QuickSettingsMsg::SubmitPassword(ssid, pw));
            }
        });
        let title_ref = pw_title.clone();
        let s = sender.clone();
        pw_entry.connect_activate(move |entry| {
            let ssid = title_ref.widget_name().to_string();
            let pw = entry.text().to_string();
            if !ssid.is_empty() && !pw.is_empty() {
                s.input(QuickSettingsMsg::SubmitPassword(ssid, pw));
            }
        });

        // Click outside the card closes Quick Settings.
        let swallow = gtk::GestureClick::new();
        swallow.connect_pressed(|g, _, _, _| {
            g.set_state(gtk::EventSequenceState::Claimed);
        });
        card.add_controller(swallow);
        let outside = gtk::GestureClick::new();
        let s = sender.clone();
        outside.connect_released(move |_, _, _, _| s.input(QuickSettingsMsg::Close));
        window.add_controller(outside);

        // Esc closes the panel (or cancels password prompt if open).
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let s = sender.clone();
        let pw_box_ref = pw_box.clone();
        keys.connect_key_pressed(move |_, key, _, _| {
            if key == gdk::Key::Escape {
                if pw_box_ref.is_visible() {
                    s.input(QuickSettingsMsg::CancelPassword);
                } else {
                    s.input(QuickSettingsMsg::Close);
                }
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });
        window.add_controller(keys);

        let model = QuickSettings {
            open: false,
            page: Page::Home,
            status: Status::default(),
            caffeine: false,
            night_light: false,
            dnd: false,
            recording: false,
            audio: AudioSnapshot::default(),
            network: NetworkSnapshot::default(),
            bluetooth: BluetoothSnapshot::default(),
            password_ssid: None,
            notice: None,
            busy: false,
            started_bt_scan: false,
            updating_sliders,
        };
        let widgets = QuickSettingsWidgets {
            card,
            back_btn,
            header_title,
            scan_btn,
            gui_btn,
            gui_btn_label,
            notice_label,
            stack,
            vol_mute_btn,
            vol_mute_icon,
            vol_scale,
            vol_pct,
            brt_row,
            brt_scale,
            brt_pct,
            wifi_tile,
            wifi_tile_icon,
            wifi_tile_sub,
            bt_tile,
            bt_tile_icon,
            bt_tile_sub,
            caf_tile,
            caf_tile_sub,
            nl_tile,
            nl_tile_sub,
            dnd_tile,
            dnd_tile_sub,
            rec_tile,
            rec_tile_sub,
            audio_list,
            net_list,
            bt_list,
            pw_box,
            pw_title,
            pw_entry,
        };
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        w: &mut QuickSettingsWidgets,
        msg: QuickSettingsMsg,
        sender: ComponentSender<Self>,
        window: &Self::Root,
    ) {
        match msg {
            QuickSettingsMsg::TogglePage(page) => {
                if self.open && self.page == page {
                    self.close(window, w);
                } else {
                    self.open = true;
                    self.set_page(page, &sender);
                    self.sync_window(window, w);
                    self.draw_header(w);
                    self.draw_home(w);
                }
            }
            QuickSettingsMsg::Navigate(page) => {
                self.set_page(page, &sender);
                self.draw_header(w);
                self.draw_home(w);
            }
            QuickSettingsMsg::Close => {
                self.close(window, w);
            }
            QuickSettingsMsg::Sync {
                status,
                caffeine,
                night_light,
                dnd,
                recording,
            } => {
                let bt_changed = self.status.bluetooth != status.bluetooth;
                let net_changed = self.status.network != status.network;
                let vol_changed =
                    self.status.volume != status.volume || self.status.muted != status.muted;
                self.status = status;
                self.caffeine = caffeine;
                self.night_light = night_light;
                self.dnd = dnd;
                self.recording = recording;
                self.draw_home(w);
                if self.open {
                    if self.page == Page::Audio && vol_changed {
                        self.fetch_audio(&sender);
                    }
                    if self.page == Page::Bluetooth && bt_changed {
                        self.fetch_bluetooth(&sender);
                    }
                    if self.page == Page::Network && net_changed {
                        self.fetch_network(false, &sender);
                    }
                }
            }
            QuickSettingsMsg::AudioLoaded(snap) => {
                self.audio = snap;
                self.draw_audio(w, &sender);
            }
            QuickSettingsMsg::NetworkLoaded(snap) => {
                self.busy = false;
                self.network = snap;
                self.draw_header(w);
                self.draw_network(w, &sender);
            }
            QuickSettingsMsg::BluetoothLoaded(snap) => {
                self.busy = false;
                self.bluetooth = snap;
                self.draw_header(w);
                self.draw_bluetooth(w, &sender);
            }
            QuickSettingsMsg::RefreshAudio => self.fetch_audio(&sender),
            QuickSettingsMsg::RefreshNetwork(rescan) => {
                if rescan {
                    self.busy = true;
                    self.notice = Some("Scanning Wi-Fi networks…".into());
                    self.draw_header(w);
                }
                self.fetch_network(rescan, &sender);
            }
            QuickSettingsMsg::RefreshBluetooth => self.fetch_bluetooth(&sender),
            QuickSettingsMsg::ToggleWifiPower => {
                let next = match self.status.network {
                    Network::Disconnected => !self.network.wifi_enabled,
                    Network::Wifi { .. } => false,
                    _ => !self.network.wifi_enabled,
                };
                let s = sender.clone();
                backends::set_wifi_enabled(next, move || {
                    glib::timeout_add_local_once(Duration::from_millis(600), move || {
                        s.input(QuickSettingsMsg::RefreshNetwork(false));
                    });
                });
            }
            QuickSettingsMsg::ToggleBtPower => {
                if let Some(adapter) = self.bluetooth.adapter_path.clone() {
                    let next = !self.bluetooth.powered;
                    let s = sender.clone();
                    backends::set_bt_powered(adapter, next, move || {
                        s.input(QuickSettingsMsg::RefreshBluetooth);
                    });
                } else {
                    // Fetch adapter path first if Bluetooth page hasn't been opened yet.
                    let s = sender.clone();
                    backends::fetch_bluetooth(move |snap| {
                        let next = !snap.powered;
                        if let Some(adapter) = snap.adapter_path {
                            let s2 = s.clone();
                            backends::set_bt_powered(adapter, next, move || {
                                s2.input(QuickSettingsMsg::RefreshBluetooth);
                            });
                        }
                    });
                }
            }
            QuickSettingsMsg::ToggleBtScan => match self.page {
                Page::Network => {
                    self.busy = true;
                    self.notice = Some("Scanning Wi-Fi networks…".into());
                    self.draw_header(w);
                    self.fetch_network(true, &sender);
                }
                Page::Bluetooth => {
                    if let Some(adapter) = self.bluetooth.adapter_path.clone() {
                        let next = !self.bluetooth.discovering;
                        self.started_bt_scan = next;
                        self.notice = if next {
                            Some("Scanning for nearby devices…".into())
                        } else {
                            None
                        };
                        let s = sender.clone();
                        backends::set_bt_discovery(adapter, next, move || {
                            s.input(QuickSettingsMsg::RefreshBluetooth);
                        });
                        if next {
                            // Refresh once after 2.5s so newly discovered devices appear.
                            let s2 = sender.clone();
                            glib::timeout_add_local_once(Duration::from_millis(2500), move || {
                                s2.input(QuickSettingsMsg::RefreshBluetooth);
                            });
                        }
                    }
                    self.draw_header(w);
                }
                Page::Audio => self.fetch_audio(&sender),
                Page::Home => {}
            },
            QuickSettingsMsg::StartPassword(ssid) => {
                self.password_ssid = Some(ssid.clone());
                self.notice = None;
                w.pw_title.set_label(&format!("Connect to {ssid}"));
                w.pw_title.set_widget_name(&ssid);
                w.pw_entry.set_text("");
                w.pw_box.set_visible(true);
                w.pw_entry.grab_focus();
                self.draw_header(w);
            }
            QuickSettingsMsg::CancelPassword => {
                self.password_ssid = None;
                w.pw_entry.set_text("");
                w.pw_box.set_visible(false);
            }
            QuickSettingsMsg::SubmitPassword(ssid, password) => {
                self.password_ssid = None;
                w.pw_entry.set_text("");
                w.pw_box.set_visible(false);
                self.notice = Some(format!("Connecting to {ssid}…"));
                self.draw_header(w);
                let s = sender.clone();
                backends::connect_wifi(ssid, Some(password), false, move |res| {
                    match res {
                        Ok(()) => s.input(QuickSettingsMsg::Notice(None)),
                        Err(e) => s.input(QuickSettingsMsg::Notice(Some(e))),
                    }
                    s.input(QuickSettingsMsg::RefreshNetwork(false));
                });
            }
            QuickSettingsMsg::ConnectWifi {
                ssid,
                saved,
                secured,
                in_use,
            } => {
                if in_use {
                    self.notice = Some(format!("Disconnecting {ssid}…"));
                    self.draw_header(w);
                    let s = sender.clone();
                    backends::disconnect_wifi(&ssid, move || {
                        s.input(QuickSettingsMsg::Notice(None));
                        s.input(QuickSettingsMsg::RefreshNetwork(false));
                    });
                } else if secured && !saved {
                    sender.input(QuickSettingsMsg::StartPassword(ssid));
                } else {
                    self.notice = Some(format!("Connecting to {ssid}…"));
                    self.draw_header(w);
                    let s = sender.clone();
                    backends::connect_wifi(ssid, None, saved, move |res| {
                        match res {
                            Ok(()) => s.input(QuickSettingsMsg::Notice(None)),
                            Err(e) => s.input(QuickSettingsMsg::Notice(Some(e))),
                        }
                        s.input(QuickSettingsMsg::RefreshNetwork(false));
                    });
                }
            }
            QuickSettingsMsg::ForgetWifi(ssid) => {
                let s = sender.clone();
                backends::forget_wifi(&ssid, move || {
                    s.input(QuickSettingsMsg::RefreshNetwork(false));
                });
            }
            QuickSettingsMsg::BtAction {
                path,
                paired,
                connected,
            } => {
                self.notice = Some(if connected {
                    "Disconnecting…".into()
                } else if paired {
                    "Connecting…".into()
                } else {
                    "Pairing and connecting…".into()
                });
                self.draw_header(w);
                let s = sender.clone();
                backends::bt_toggle_device(path, paired, connected, move |res| {
                    match res {
                        Ok(()) => s.input(QuickSettingsMsg::Notice(None)),
                        Err(e) => s.input(QuickSettingsMsg::Notice(Some(e))),
                    }
                    s.input(QuickSettingsMsg::RefreshBluetooth);
                });
            }
            QuickSettingsMsg::BtForget(dev_path) => {
                if let Some(adapter) = self.bluetooth.adapter_path.clone() {
                    let s = sender.clone();
                    backends::bt_forget_device(adapter, dev_path, move || {
                        s.input(QuickSettingsMsg::RefreshBluetooth);
                    });
                }
            }
            QuickSettingsMsg::Notice(text) => {
                self.notice = text;
                self.draw_header(w);
            }
            QuickSettingsMsg::OpenGui(program) => {
                self.close(window, w);
                backends::launch_gui(program);
            }
        }
    }
}

impl QuickSettings {
    fn close(&mut self, window: &gtk::Window, w: &QuickSettingsWidgets) {
        self.stop_bt_scan_if_needed();
        self.open = false;
        self.password_ssid = None;
        self.notice = None;
        w.pw_entry.set_text("");
        w.pw_box.set_visible(false);
        self.sync_window(window, w);
    }

    fn stop_bt_scan_if_needed(&mut self) {
        if self.started_bt_scan {
            self.started_bt_scan = false;
            if let Some(adapter) = self.bluetooth.adapter_path.clone() {
                backends::set_bt_discovery(adapter, false, || {});
            }
        }
    }

    fn set_page(&mut self, page: Page, sender: &ComponentSender<Self>) {
        if self.page == Page::Bluetooth && page != Page::Bluetooth {
            self.stop_bt_scan_if_needed();
        }
        self.page = page;
        self.notice = None;
        self.password_ssid = None;
        match page {
            Page::Home => {
                // Keep BT/Network snapshots fresh in background for toggle tiles.
                self.fetch_bluetooth(sender);
            }
            Page::Audio => self.fetch_audio(sender),
            Page::Network => self.fetch_network(false, sender),
            Page::Bluetooth => self.fetch_bluetooth(sender),
        }
    }

    fn sync_window(&self, window: &gtk::Window, w: &QuickSettingsWidgets) {
        if window.is_visible() != self.open {
            window.set_visible(self.open);
            set_class(&w.card, "shown", self.open);
        }
        w.stack.set_visible_child_name(match self.page {
            Page::Home => "home",
            Page::Audio => "audio",
            Page::Network => "network",
            Page::Bluetooth => "bluetooth",
        });
    }

    fn draw_header(&self, w: &QuickSettingsWidgets) {
        w.stack.set_visible_child_name(match self.page {
            Page::Home => "home",
            Page::Audio => "audio",
            Page::Network => "network",
            Page::Bluetooth => "bluetooth",
        });

        let (title, show_back, show_scan, scan_tip, gui_label) = match self.page {
            Page::Home => ("Quick Settings", false, false, "", None),
            Page::Audio => ("Audio", true, true, "Refresh audio", Some("Mixer")),
            Page::Network => ("Wi-Fi", true, true, "Scan networks", Some("Editor")),
            Page::Bluetooth => (
                "Bluetooth",
                true,
                true,
                if self.bluetooth.discovering {
                    "Stop scanning"
                } else {
                    "Scan for devices"
                },
                Some("Overskride"),
            ),
        };
        w.header_title.set_label(title);
        w.back_btn.set_visible(show_back);
        w.scan_btn.set_visible(show_scan);
        if show_scan {
            w.scan_btn.set_tooltip_text(Some(scan_tip));
            set_class(
                &w.scan_btn,
                "active",
                self.busy || (self.page == Page::Bluetooth && self.bluetooth.discovering),
            );
        }
        if let Some(lbl) = gui_label {
            w.gui_btn.set_visible(true);
            w.gui_btn_label.set_label(lbl);
            w.gui_btn
                .set_tooltip_text(Some(&format!("Open {lbl} (full GUI)")));
        } else {
            w.gui_btn.set_visible(false);
        }

        if let Some(note) = &self.notice {
            w.notice_label.set_label(note);
            w.notice_label.set_visible(true);
        } else {
            w.notice_label.set_visible(false);
        }
    }

    fn draw_home(&self, w: &QuickSettingsWidgets) {
        self.updating_sliders.set(true);
        if let Some(v) = self.status.volume {
            w.vol_scale.set_value(v.min(100) as f64);
            w.vol_pct.set_label(&format!("{v}%"));
            let icon = match (self.status.muted, v) {
                (true, _) => "volume_off",
                (_, 0) => "volume_mute",
                (_, ..=45) => "volume_down",
                _ => "volume_up",
            };
            w.vol_mute_icon.set_label(icon);
            set_class(&w.vol_mute_btn, "muted", self.status.muted || v == 0);
        }
        w.brt_row.set_visible(self.status.brightness.is_some());
        if let Some(b) = self.status.brightness {
            w.brt_scale.set_value(b.clamp(5, 100) as f64);
            w.brt_pct.set_label(&format!("{b}%"));
        }
        self.updating_sliders.set(false);

        // Wi-Fi / Network tile
        let (wifi_on, wifi_icon, wifi_sub) = match &self.status.network {
            Network::Wifi { ssid, .. } => (true, "wifi", ssid.clone()),
            Network::Wired { name } => (true, "lan", name.clone()),
            Network::Disconnected => (false, "wifi_off", "Off".into()),
            Network::Missing => (false, "wifi_off", "Unavailable".into()),
        };
        w.wifi_tile_icon.set_label(wifi_icon);
        w.wifi_tile_sub.set_label(&wifi_sub);
        set_class(&w.wifi_tile, "active", wifi_on);

        // Bluetooth tile
        let (bt_on, bt_icon, bt_sub) = match &self.status.bluetooth {
            Bluetooth::Connected(names) if names.len() == 1 => {
                (true, "bluetooth_connected", names[0].clone())
            }
            Bluetooth::Connected(names) => (
                true,
                "bluetooth_connected",
                format!("{} connected", names.len()),
            ),
            Bluetooth::On => (true, "bluetooth", "On".into()),
            Bluetooth::Off => (false, "bluetooth_disabled", "Off".into()),
            Bluetooth::Missing => (false, "bluetooth_disabled", "Unavailable".into()),
        };
        w.bt_tile_icon.set_label(bt_icon);
        w.bt_tile_sub.set_label(&bt_sub);
        set_class(&w.bt_tile, "active", bt_on);

        // Caffeine, Night Light, Do Not Disturb & Record tiles
        w.caf_tile_sub
            .set_label(if self.caffeine { "Active" } else { "Off" });
        set_class(&w.caf_tile, "active", self.caffeine);

        w.nl_tile_sub
            .set_label(if self.night_light { "4500 K" } else { "Off" });
        set_class(&w.nl_tile, "active", self.night_light);

        w.dnd_tile_sub
            .set_label(if self.dnd { "Active" } else { "Off" });
        set_class(&w.dnd_tile, "active", self.dnd);

        w.rec_tile_sub.set_label(if self.recording {
            "Click to stop"
        } else {
            "Region"
        });
        set_class(&w.rec_tile, "recording", self.recording);
    }

    fn draw_audio(&self, w: &QuickSettingsWidgets, sender: &ComponentSender<Self>) {
        clear_box(&w.audio_list);

        // Output devices
        w.audio_list.append(&section_header("Output"));
        for sink in &self.audio.sinks {
            let row = device_row(
                if sink.is_default {
                    "volume_up"
                } else {
                    "speaker"
                },
                &sink.description,
                sink.is_default,
                None,
            );
            let name = sink.name.clone();
            let s = sender.clone();
            row.connect_clicked(move |_| {
                let s = s.clone();
                backends::set_default_sink(&name, move || s.input(QuickSettingsMsg::RefreshAudio));
            });
            w.audio_list.append(&row);
        }

        // Microphone slider + input devices
        if !self.audio.sources.is_empty() {
            w.audio_list.append(&section_header("Input"));
            if let Some(def) = self
                .audio
                .sources
                .iter()
                .find(|s| s.is_default)
                .or_else(|| self.audio.sources.first())
            {
                let mic_row = gtk::Box::builder()
                    .spacing(8)
                    .valign(gtk::Align::Center)
                    .css_classes(["qs-section"])
                    .build();
                let mic_btn = icon_btn(
                    if def.muted { "mic_off" } else { "mic" },
                    if def.muted {
                        &["qs-slider-btn", "muted"]
                    } else {
                        &["qs-slider-btn"]
                    },
                );
                let s = sender.clone();
                mic_btn.connect_clicked(move |_| {
                    let s = s.clone();
                    backends::toggle_default_source_mute(move || {
                        s.input(QuickSettingsMsg::RefreshAudio)
                    });
                });
                let scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, 100.0, 1.0);
                scale.set_draw_value(false);
                scale.set_hexpand(true);
                scale.add_css_class("qs-scale");
                scale.set_value(def.volume.min(100) as f64);
                let pct_lbl = gtk::Label::builder()
                    .label(format!("{}%", def.volume))
                    .width_chars(4)
                    .xalign(1.0)
                    .css_classes(["qs-pct"])
                    .build();
                let pct_clone = pct_lbl.clone();
                scale.connect_value_changed(move |sc| {
                    let v = sc.value().round() as u32;
                    pct_clone.set_label(&format!("{v}%"));
                    backends::set_default_source_volume(v);
                });
                mic_row.append(&mic_btn);
                mic_row.append(&scale);
                mic_row.append(&pct_lbl);
                w.audio_list.append(&mic_row);
            }

            if self.audio.sources.len() > 1 {
                for src in &self.audio.sources {
                    let row = device_row("mic", &src.description, src.is_default, None);
                    let name = src.name.clone();
                    let s = sender.clone();
                    row.connect_clicked(move |_| {
                        let s = s.clone();
                        backends::set_default_source(&name, move || {
                            s.input(QuickSettingsMsg::RefreshAudio)
                        });
                    });
                    w.audio_list.append(&row);
                }
            }
        }

        // Per-application playback streams
        if !self.audio.streams.is_empty() {
            w.audio_list.append(&section_header("Applications"));
            for st in &self.audio.streams {
                let card = gtk::Box::builder()
                    .orientation(gtk::Orientation::Vertical)
                    .spacing(6)
                    .css_classes(["qs-section"])
                    .build();
                let title = if st.media.is_empty() || st.media == st.app {
                    st.app.clone()
                } else {
                    format!("{} · {}", st.app, st.media)
                };
                let lbl = gtk::Label::builder()
                    .label(&title)
                    .xalign(0.0)
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .css_classes(["qs-row-title"])
                    .build();
                let slider_row = gtk::Box::builder()
                    .spacing(8)
                    .valign(gtk::Align::Center)
                    .build();
                let mute_btn = icon_btn(
                    if st.muted { "volume_off" } else { "volume_up" },
                    if st.muted {
                        &["qs-slider-btn", "muted"]
                    } else {
                        &["qs-slider-btn"]
                    },
                );
                let idx = st.index;
                let s = sender.clone();
                mute_btn.connect_clicked(move |_| {
                    let s = s.clone();
                    backends::toggle_stream_mute(idx, move || {
                        s.input(QuickSettingsMsg::RefreshAudio)
                    });
                });
                let scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, 100.0, 1.0);
                scale.set_draw_value(false);
                scale.set_hexpand(true);
                scale.add_css_class("qs-scale");
                scale.set_value(st.volume.min(100) as f64);
                let pct = gtk::Label::builder()
                    .label(format!("{}%", st.volume))
                    .width_chars(4)
                    .xalign(1.0)
                    .css_classes(["qs-pct"])
                    .build();
                let pct_c = pct.clone();
                scale.connect_value_changed(move |sc| {
                    let v = sc.value().round() as u32;
                    pct_c.set_label(&format!("{v}%"));
                    backends::set_stream_volume(idx, v);
                });
                slider_row.append(&mute_btn);
                slider_row.append(&scale);
                slider_row.append(&pct);
                card.append(&lbl);
                card.append(&slider_row);
                w.audio_list.append(&card);
            }
        }
    }

    fn draw_network(&self, w: &QuickSettingsWidgets, sender: &ComponentSender<Self>) {
        clear_box(&w.net_list);

        if let Some(wired) = &self.network.active_wired {
            let chip = gtk::Box::builder()
                .spacing(8)
                .css_classes(["qs-section", "qs-wired-chip"])
                .build();
            chip.append(&sym("lan"));
            chip.append(
                &gtk::Label::builder()
                    .label(format!("Wired · {wired}"))
                    .xalign(0.0)
                    .hexpand(true)
                    .css_classes(["qs-row-title"])
                    .build(),
            );
            w.net_list.append(&chip);
        }

        // Wi-Fi power switch row
        let power_row = gtk::Box::builder()
            .spacing(10)
            .valign(gtk::Align::Center)
            .css_classes(["qs-section"])
            .build();
        power_row.append(
            &gtk::Label::builder()
                .label("Wi-Fi Radio")
                .xalign(0.0)
                .hexpand(true)
                .css_classes(["qs-row-title"])
                .build(),
        );
        let sw = gtk::Switch::builder()
            .active(self.network.wifi_enabled)
            .valign(gtk::Align::Center)
            .build();
        let s = sender.clone();
        sw.connect_state_set(move |_, _| {
            s.input(QuickSettingsMsg::ToggleWifiPower);
            glib::Propagation::Proceed
        });
        power_row.append(&sw);
        w.net_list.append(&power_row);

        if !self.network.wifi_enabled {
            w.net_list.append(&empty_label("Wi-Fi is turned off"));
            return;
        }
        if self.network.networks.is_empty() {
            w.net_list.append(&empty_label("No Wi-Fi networks found"));
            return;
        }

        for net in &self.network.networks {
            let icon = match net.signal {
                0..=20 => "signal_wifi_0_bar",
                21..=45 => "network_wifi_1_bar",
                46..=70 => "network_wifi_2_bar",
                71..=89 => "network_wifi_3_bar",
                _ => "wifi",
            };
            let right_tag = if net.in_use {
                Some("Connected".to_string())
            } else if net.secured && !net.saved {
                Some("lock".to_string())
            } else if net.saved {
                Some("Saved".to_string())
            } else {
                None
            };

            let row_wrap = gtk::Box::builder().spacing(6).build();
            let btn = device_row(icon, &net.ssid, net.in_use, right_tag.as_deref());
            btn.set_hexpand(true);
            let ssid = net.ssid.clone();
            let saved = net.saved;
            let secured = net.secured;
            let in_use = net.in_use;
            let s = sender.clone();
            btn.connect_clicked(move |_| {
                s.input(QuickSettingsMsg::ConnectWifi {
                    ssid: ssid.clone(),
                    saved,
                    secured,
                    in_use,
                });
            });
            row_wrap.append(&btn);

            if net.saved {
                let forget = icon_btn("delete", &["qs-row-action"]);
                forget.set_tooltip_text(Some("Forget network"));
                let ssid = net.ssid.clone();
                let s = sender.clone();
                forget
                    .connect_clicked(move |_| s.input(QuickSettingsMsg::ForgetWifi(ssid.clone())));
                row_wrap.append(&forget);
            }
            w.net_list.append(&row_wrap);
        }
    }

    fn draw_bluetooth(&self, w: &QuickSettingsWidgets, sender: &ComponentSender<Self>) {
        clear_box(&w.bt_list);

        if self.bluetooth.adapter_path.is_none() {
            w.bt_list.append(&empty_label("No Bluetooth adapter found"));
            return;
        }

        let power_row = gtk::Box::builder()
            .spacing(10)
            .valign(gtk::Align::Center)
            .css_classes(["qs-section"])
            .build();
        power_row.append(
            &gtk::Label::builder()
                .label("Bluetooth")
                .xalign(0.0)
                .hexpand(true)
                .css_classes(["qs-row-title"])
                .build(),
        );
        let sw = gtk::Switch::builder()
            .active(self.bluetooth.powered)
            .valign(gtk::Align::Center)
            .build();
        let s = sender.clone();
        sw.connect_state_set(move |_, _| {
            s.input(QuickSettingsMsg::ToggleBtPower);
            glib::Propagation::Proceed
        });
        power_row.append(&sw);
        w.bt_list.append(&power_row);

        if !self.bluetooth.powered {
            w.bt_list.append(&empty_label("Bluetooth is turned off"));
            return;
        }
        if self.bluetooth.devices.is_empty() {
            w.bt_list
                .append(&empty_label("No devices yet — click Scan above"));
            return;
        }

        for dev in &self.bluetooth.devices {
            let badge = match (dev.connected, dev.battery, dev.paired) {
                (true, Some(b), _) => Some(format!("Connected · {b}%")),
                (true, None, _) => Some("Connected".into()),
                (false, _, true) => Some("Paired".into()),
                (false, _, false) => Some("Pair".into()),
            };

            let row_wrap = gtk::Box::builder().spacing(6).build();
            let btn = device_row(
                backends::bt_symbol(&dev.icon),
                &dev.name,
                dev.connected,
                badge.as_deref(),
            );
            btn.set_hexpand(true);
            let path = dev.path.clone();
            let paired = dev.paired;
            let connected = dev.connected;
            let s = sender.clone();
            btn.connect_clicked(move |_| {
                s.input(QuickSettingsMsg::BtAction {
                    path: path.clone(),
                    paired,
                    connected,
                });
            });
            row_wrap.append(&btn);

            if dev.paired {
                let forget = icon_btn("delete", &["qs-row-action"]);
                forget.set_tooltip_text(Some("Forget device"));
                let path = dev.path.clone();
                let s = sender.clone();
                forget.connect_clicked(move |_| s.input(QuickSettingsMsg::BtForget(path.clone())));
                row_wrap.append(&forget);
            }
            w.bt_list.append(&row_wrap);
        }
    }

    fn fetch_audio(&self, sender: &ComponentSender<Self>) {
        let s = sender.input_sender().clone();
        backends::fetch_audio(move |snap| s.emit(QuickSettingsMsg::AudioLoaded(snap)));
    }

    fn fetch_network(&self, rescan: bool, sender: &ComponentSender<Self>) {
        let s = sender.input_sender().clone();
        backends::fetch_network(rescan, move |snap| {
            s.emit(QuickSettingsMsg::NetworkLoaded(snap));
        });
    }

    fn fetch_bluetooth(&self, sender: &ComponentSender<Self>) {
        let s = sender.input_sender().clone();
        backends::fetch_bluetooth(move |snap| s.emit(QuickSettingsMsg::BluetoothLoaded(snap)));
    }
}

// ---- Widget builders -----------------------------------------------------------------------------------------

fn sym(name: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(name)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .xalign(0.5)
        .yalign(0.5)
        .css_classes(["symbol"])
        .build()
}

fn icon_btn(icon: &str, classes: &[&str]) -> gtk::Button {
    let g = sym(icon);
    gtk::Button::builder()
        .child(&g)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .css_classes(classes)
        .build()
}

fn build_split_tile(
    icon: &str,
    title: &str,
    sub: &str,
    on_toggle: impl Fn() + 'static,
    on_more: impl Fn() + 'static,
) -> (gtk::Box, gtk::Label, gtk::Label) {
    let container = gtk::Box::builder()
        .css_classes(["qs-tile", "qs-split-tile"])
        .build();

    let main_btn = gtk::Button::builder()
        .hexpand(true)
        .css_classes(["qs-tile-main"])
        .build();
    let main_box = gtk::Box::builder()
        .spacing(10)
        .valign(gtk::Align::Center)
        .build();
    let icon_lbl = sym(icon);
    let text_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .valign(gtk::Align::Center)
        .hexpand(true)
        .build();
    let title_lbl = gtk::Label::builder()
        .label(title)
        .xalign(0.0)
        .css_classes(["qs-tile-title"])
        .build();
    let sub_lbl = gtk::Label::builder()
        .label(sub)
        .xalign(0.0)
        .ellipsize(gtk::pango::EllipsizeMode::End)
        .max_width_chars(12)
        .css_classes(["qs-tile-sub"])
        .build();
    text_box.append(&title_lbl);
    text_box.append(&sub_lbl);
    main_box.append(&icon_lbl);
    main_box.append(&text_box);
    main_btn.set_child(Some(&main_box));
    main_btn.connect_clicked(move |_| on_toggle());

    let more_btn = icon_btn("chevron_right", &["qs-tile-more"]);
    more_btn.set_tooltip_text(Some(&format!("Open {title}")));
    more_btn.connect_clicked(move |_| on_more());

    container.append(&main_btn);
    container.append(&more_btn);
    (container, icon_lbl, sub_lbl)
}

fn build_simple_tile(
    icon: &str,
    title: &str,
    sub: &str,
    on_click: impl Fn() + 'static,
) -> (gtk::Button, gtk::Label) {
    let btn = gtk::Button::builder().css_classes(["qs-tile"]).build();
    let inner = gtk::Box::builder()
        .spacing(10)
        .valign(gtk::Align::Center)
        .build();
    let icon_lbl = sym(icon);
    let text_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .valign(gtk::Align::Center)
        .hexpand(true)
        .build();
    let title_lbl = gtk::Label::builder()
        .label(title)
        .xalign(0.0)
        .css_classes(["qs-tile-title"])
        .build();
    let sub_lbl = gtk::Label::builder()
        .label(sub)
        .xalign(0.0)
        .css_classes(["qs-tile-sub"])
        .build();
    text_box.append(&title_lbl);
    text_box.append(&sub_lbl);
    inner.append(&icon_lbl);
    inner.append(&text_box);
    btn.set_child(Some(&inner));
    btn.connect_clicked(move |_| on_click());
    (btn, sub_lbl)
}

fn device_row(icon: &str, title: &str, active: bool, trailing: Option<&str>) -> gtk::Button {
    let btn = gtk::Button::builder()
        .css_classes(if active {
            &["qs-row", "active"][..]
        } else {
            &["qs-row"][..]
        })
        .build();
    let inner = gtk::Box::builder()
        .spacing(10)
        .valign(gtk::Align::Center)
        .build();
    inner.append(&sym(icon));
    inner.append(
        &gtk::Label::builder()
            .label(title)
            .xalign(0.0)
            .hexpand(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["qs-row-title"])
            .build(),
    );
    if let Some(tag) = trailing {
        if tag == "lock" {
            let lock = sym("lock");
            lock.add_css_class("qs-row-sub");
            inner.append(&lock);
        } else {
            inner.append(
                &gtk::Label::builder()
                    .label(tag)
                    .css_classes(["qs-row-sub"])
                    .build(),
            );
        }
    }
    if active {
        inner.append(&sym("check"));
    }
    btn.set_child(Some(&inner));
    btn
}

fn section_header(text: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(text)
        .xalign(0.0)
        .css_classes(["qs-section-title"])
        .build()
}

fn empty_label(text: &str) -> gtk::Label {
    gtk::Label::builder()
        .label(text)
        .halign(gtk::Align::Center)
        .margin_top(14)
        .margin_bottom(14)
        .css_classes(["qs-empty"])
        .build()
}

fn scrolled(child: &impl IsA<gtk::Widget>, max_height: i32) -> gtk::ScrolledWindow {
    gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .vscrollbar_policy(gtk::PolicyType::Automatic)
        .propagate_natural_height(true)
        .max_content_height(max_height)
        .child(child)
        .build()
}

fn clear_box(b: &gtk::Box) {
    while let Some(child) = b.first_child() {
        b.remove(&child);
    }
}

fn set_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}
