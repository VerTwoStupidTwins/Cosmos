//! Material 3 Expressive Media Player dropdown (`cosmos-shell media` / Mod+Alt+M / bar media island):
//! - Clean matte M3 card anchored top-left below the bar's media island (stays closed when nothing is playing).
//! - Shows rounded 96x96 album art (async `file://` and `https://` loading cached in memory), track title,
//!   artist, album, clickable player switcher chips when multiple MPRIS players exist, focus-player (`Raise`) button,
//!   thick M3 seek slider (polled every 1s only while open and playing), and expressive transport controls.
//! - Keyboard shortcuts while open: Space (play/pause), Left/Right (prev/next), Shift+Left/Right (seek ±10s),
//!   Tab (switch player), Esc (close).

use std::cell::Cell;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::rc::Rc;
use std::thread;
use std::time::Duration;

use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::gtk::gdk_pixbuf;
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, glib};
use relm4::{Component, ComponentParts, ComponentSender};

use crate::activity::{self, LoopStatus, Media};

const ART_SIZE: i32 = 96;
const SEEK_STEP_US: i64 = 10_000_000;

#[derive(Debug)]
pub struct DecodedArt {
    url: String,
    width: i32,
    height: i32,
    stride: usize,
    has_alpha: bool,
    pixels: Vec<u8>,
}

#[derive(Debug)]
pub enum MediaMsg {
    Toggle,
    Close,
    Sync {
        players: Vec<Media>,
        picked: Option<String>,
    },
    PickPlayer(String),
    CyclePlayer,
    PlayPause,
    Previous,
    Next,
    SeekTo(f64),
    SeekDelta(i64),
    ToggleShuffle,
    CycleLoop,
    RaisePlayer,
    PositionTick,
    PositionLoaded(String, i64),
    ArtReady(DecodedArt),
    ArtFailed(String),
}

#[derive(Debug)]
pub enum MediaOutput {
    /// Emitted when the user picks a player so the top bar and hardware media keys follow it too.
    Picked(String),
}

pub struct MediaPanel {
    open: bool,
    players: Vec<Media>,
    picked: Option<String>,
    position_us: i64,
    pos_timer: Option<glib::SourceId>,
    updating_slider: Rc<Cell<bool>>,
    art_cache: HashMap<String, gdk::MemoryTexture>,
    art_inflight: HashSet<String>,
}

pub struct MediaWidgets {
    card: gtk::Box,
    header_players: gtk::Box,
    raise_btn: gtk::Button,
    art_pic: gtk::Picture,
    art_fallback: gtk::Label,
    title: gtk::Label,
    artist: gtk::Label,
    album: gtk::Label,
    seek_row: gtk::Box,
    pos_label: gtk::Label,
    seek_scale: gtk::Scale,
    len_label: gtk::Label,
    shuffle_btn: gtk::Button,
    prev_btn: gtk::Button,
    play_btn: gtk::Button,
    play_icon: gtk::Label,
    next_btn: gtk::Button,
    loop_btn: gtk::Button,
    loop_icon: gtk::Label,
}

impl Component for MediaPanel {
    type CommandOutput = ();
    type Input = MediaMsg;
    type Output = MediaOutput;
    type Init = ();
    type Root = gtk::Window;
    type Widgets = MediaWidgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder().css_classes(["cosmos-media"]).build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-media"));
        window.set_layer(Layer::Overlay);
        for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
            window.set_anchor(edge, true);
        }
        window.set_exclusive_zone(-1);
        window.set_keyboard_mode(KeyboardMode::Exclusive);

        let updating_slider = Rc::new(Cell::new(false));

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(14)
            .halign(gtk::Align::Start)
            .valign(gtk::Align::Start)
            .margin_top(58)
            .margin_start(12)
            .width_request(404)
            .css_classes(["med-card"])
            .build();

        // ---- Header: player identity / switcher chips + focus player button ----
        let header = gtk::Box::builder()
            .spacing(8)
            .valign(gtk::Align::Center)
            .build();
        let header_players = gtk::Box::builder()
            .spacing(6)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        let raise_btn = icon_btn("open_in_new", &["med-icon-btn"]);
        raise_btn.set_tooltip_text(Some("Focus player"));
        raise_btn.set_visible(false);
        let s = sender.clone();
        raise_btn.connect_clicked(move |_| s.input(MediaMsg::RaisePlayer));
        header.append(&header_players);
        header.append(&raise_btn);
        card.append(&header);

        // ---- Main track row: 96x96 rounded album art + title / artist / album ----
        let body = gtk::Box::builder()
            .spacing(14)
            .valign(gtk::Align::Center)
            .build();

        let art_frame = gtk::Box::builder()
            .overflow(gtk::Overflow::Hidden)
            .valign(gtk::Align::Center)
            .css_classes(["med-art-frame"])
            .build();
        let art_overlay = gtk::Overlay::new();
        let art_spacer = gtk::Box::builder()
            .width_request(ART_SIZE)
            .height_request(ART_SIZE)
            .build();
        let art_fallback = gtk::Label::builder()
            .label("music_note")
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .css_classes(["symbol", "med-art-fallback"])
            .build();
        let art_pic = gtk::Picture::builder()
            .content_fit(gtk::ContentFit::Cover)
            .can_shrink(true)
            .hexpand(true)
            .vexpand(true)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::Fill)
            .visible(false)
            .build();
        art_overlay.set_child(Some(&art_spacer));
        art_overlay.add_overlay(&art_fallback);
        art_overlay.add_overlay(&art_pic);
        art_frame.append(&art_overlay);

        let meta_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(3)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        let title = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(gtk::pango::WrapMode::WordChar)
            .lines(2)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["med-title"])
            .build();
        let artist = gtk::Label::builder()
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["med-artist"])
            .build();
        let album = gtk::Label::builder()
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["med-album"])
            .build();
        meta_col.append(&title);
        meta_col.append(&artist);
        meta_col.append(&album);

        body.append(&art_frame);
        body.append(&meta_col);
        card.append(&body);

        // ---- Seek slider row ----
        let seek_row = gtk::Box::builder()
            .spacing(10)
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        let pos_label = gtk::Label::builder()
            .label("0:00")
            .css_classes(["med-time"])
            .build();
        let seek_scale = gtk::Scale::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .draw_value(false)
            .css_classes(["med-scale"])
            .build();
        seek_scale.set_range(0.0, 1.0);
        let guard = updating_slider.clone();
        let s = sender.clone();
        seek_scale.connect_value_changed(move |sc| {
            if !guard.get() {
                s.input(MediaMsg::SeekTo(sc.value()));
            }
        });
        let len_label = gtk::Label::builder()
            .label("0:00")
            .css_classes(["med-time"])
            .build();
        seek_row.append(&pos_label);
        seek_row.append(&seek_scale);
        seek_row.append(&len_label);
        card.append(&seek_row);

        // ---- Transport controls row ----
        let controls = gtk::Box::builder()
            .spacing(10)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .build();

        let shuffle_btn = icon_btn("shuffle", &["med-ctrl-btn", "med-toggle"]);
        shuffle_btn.set_tooltip_text(Some("Shuffle"));
        shuffle_btn.set_visible(false);
        let s = sender.clone();
        shuffle_btn.connect_clicked(move |_| s.input(MediaMsg::ToggleShuffle));

        let prev_btn = icon_btn("skip_previous", &["med-ctrl-btn"]);
        prev_btn.set_tooltip_text(Some("Previous"));
        let s = sender.clone();
        prev_btn.connect_clicked(move |_| s.input(MediaMsg::Previous));

        let play_icon = sym("play_arrow");
        let play_btn = gtk::Button::builder()
            .css_classes(["med-play-btn"])
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .focusable(false)
            .tooltip_text("Play / Pause")
            .build();
        play_btn.set_child(Some(&play_icon));
        let s = sender.clone();
        play_btn.connect_clicked(move |_| s.input(MediaMsg::PlayPause));

        let next_btn = icon_btn("skip_next", &["med-ctrl-btn"]);
        next_btn.set_tooltip_text(Some("Next"));
        let s = sender.clone();
        next_btn.connect_clicked(move |_| s.input(MediaMsg::Next));

        let loop_icon = sym("repeat");
        let loop_btn = gtk::Button::builder()
            .css_classes(["med-ctrl-btn", "med-toggle"])
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .focusable(false)
            .tooltip_text("Loop")
            .visible(false)
            .build();
        loop_btn.set_child(Some(&loop_icon));
        let s = sender.clone();
        loop_btn.connect_clicked(move |_| s.input(MediaMsg::CycleLoop));

        controls.append(&shuffle_btn);
        controls.append(&prev_btn);
        controls.append(&play_btn);
        controls.append(&next_btn);
        controls.append(&loop_btn);
        card.append(&controls);

        window.set_child(Some(&card));

        // Click outside closes.
        let swallow = gtk::GestureClick::new();
        swallow.connect_pressed(|g, _, _, _| {
            g.set_state(gtk::EventSequenceState::Claimed);
        });
        card.add_controller(swallow);
        let outside = gtk::GestureClick::new();
        let s = sender.clone();
        outside.connect_released(move |_, _, _, _| s.input(MediaMsg::Close));
        window.add_controller(outside);

        // Keyboard shortcuts while open.
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let s = sender.clone();
        keys.connect_key_pressed(move |_, key, _, mods| {
            let shift = mods.contains(gdk::ModifierType::SHIFT_MASK);
            let msg = match key {
                gdk::Key::Escape => MediaMsg::Close,
                gdk::Key::space => MediaMsg::PlayPause,
                gdk::Key::Left if shift => MediaMsg::SeekDelta(-SEEK_STEP_US),
                gdk::Key::Right if shift => MediaMsg::SeekDelta(SEEK_STEP_US),
                gdk::Key::Left => MediaMsg::Previous,
                gdk::Key::Right => MediaMsg::Next,
                gdk::Key::Tab => MediaMsg::CyclePlayer,
                _ => return glib::Propagation::Proceed,
            };
            s.input(msg);
            glib::Propagation::Stop
        });
        window.add_controller(keys);

        let model = MediaPanel {
            open: false,
            players: Vec::new(),
            picked: None,
            position_us: 0,
            pos_timer: None,
            updating_slider,
            art_cache: HashMap::new(),
            art_inflight: HashSet::new(),
        };
        let widgets = MediaWidgets {
            card,
            header_players,
            raise_btn,
            art_pic,
            art_fallback,
            title,
            artist,
            album,
            seek_row,
            pos_label,
            seek_scale,
            len_label,
            shuffle_btn,
            prev_btn,
            play_btn,
            play_icon,
            next_btn,
            loop_btn,
            loop_icon,
        };
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        w: &mut MediaWidgets,
        msg: MediaMsg,
        sender: ComponentSender<Self>,
        window: &Self::Root,
    ) {
        match msg {
            MediaMsg::Toggle => {
                if self.open {
                    self.close(window, w);
                } else if self.active_player().is_some() {
                    self.open = true;
                    self.sync_window(window, w);
                    self.render(w, &sender);
                    self.refresh_position(&sender);
                    self.sync_timer(&sender);
                }
            }
            MediaMsg::Close => self.close(window, w),
            MediaMsg::Sync { players, picked } => {
                let prev_bus = self.active_player().map(|p| p.bus_name.clone());
                let prev_title = self.active_player().map(|p| p.title.clone());
                self.players = players;
                self.picked = picked;
                if self.open && self.active_player().is_none() {
                    self.close(window, w);
                    return;
                }
                if self.open {
                    let cur_bus = self.active_player().map(|p| p.bus_name.clone());
                    let cur_title = self.active_player().map(|p| p.title.clone());
                    if cur_bus != prev_bus || cur_title != prev_title {
                        self.position_us = 0;
                        self.refresh_position(&sender);
                    }
                    self.render(w, &sender);
                    self.sync_timer(&sender);
                }
            }
            MediaMsg::PickPlayer(bus) => {
                self.picked = Some(bus.clone());
                self.position_us = 0;
                let _ = sender.output(MediaOutput::Picked(bus));
                self.render(w, &sender);
                self.refresh_position(&sender);
                self.sync_timer(&sender);
            }
            MediaMsg::CyclePlayer => {
                if self.players.len() < 2 {
                    return;
                }
                let cur_idx = self
                    .active_player()
                    .and_then(|cur| self.players.iter().position(|p| p.bus_name == cur.bus_name))
                    .unwrap_or(0);
                let next_bus = self.players[(cur_idx + 1) % self.players.len()]
                    .bus_name
                    .clone();
                self.picked = Some(next_bus.clone());
                self.position_us = 0;
                let _ = sender.output(MediaOutput::Picked(next_bus));
                self.render(w, &sender);
                self.refresh_position(&sender);
                self.sync_timer(&sender);
            }
            MediaMsg::PlayPause => {
                if let Some(p) = self.active_player() {
                    activity::media_call(&p.bus_name, "PlayPause");
                }
            }
            MediaMsg::Previous => {
                if let Some(p) = self.active_player()
                    && p.can_go_previous
                {
                    activity::media_call(&p.bus_name, "Previous");
                }
            }
            MediaMsg::Next => {
                if let Some(p) = self.active_player()
                    && p.can_go_next
                {
                    activity::media_call(&p.bus_name, "Next");
                }
            }
            MediaMsg::SeekTo(secs) => {
                if let Some(p) = self.active_player().cloned()
                    && p.can_seek
                    && p.length_us > 0
                {
                    let target = ((secs * 1_000_000.0).round() as i64).clamp(0, p.length_us);
                    let prev = self.position_us;
                    self.position_us = target;
                    w.pos_label.set_label(&format_time(target));
                    activity::media_set_position(&p.bus_name, p.track_id.as_deref(), target, prev);
                }
            }
            MediaMsg::SeekDelta(delta_us) => {
                if let Some(p) = self.active_player().cloned()
                    && p.can_seek
                {
                    let max = if p.length_us > 0 {
                        p.length_us
                    } else {
                        i64::MAX
                    };
                    self.position_us = (self.position_us + delta_us).clamp(0, max);
                    self.draw_progress(w);
                    activity::media_seek(&p.bus_name, delta_us);
                }
            }
            MediaMsg::ToggleShuffle => {
                if let Some(p) = self.active_player()
                    && let Some(cur) = p.shuffle
                {
                    activity::media_set_shuffle(&p.bus_name, !cur);
                }
            }
            MediaMsg::CycleLoop => {
                if let Some(p) = self.active_player()
                    && let Some(cur) = p.loop_status
                {
                    activity::media_set_loop(&p.bus_name, cur.next());
                }
            }
            MediaMsg::RaisePlayer => {
                if let Some(p) = self.active_player() {
                    activity::media_raise(&p.bus_name);
                    self.close(window, w);
                }
            }
            MediaMsg::PositionTick => {
                if self.open {
                    self.refresh_position(&sender);
                }
            }
            MediaMsg::PositionLoaded(bus, pos_us) => {
                if self.open && self.active_player().is_some_and(|p| p.bus_name == bus) {
                    self.position_us = pos_us;
                    self.draw_progress(w);
                }
            }
            MediaMsg::ArtReady(art) => {
                self.art_inflight.remove(&art.url);
                let fmt = if art.has_alpha {
                    gdk::MemoryFormat::R8g8b8a8
                } else {
                    gdk::MemoryFormat::R8g8b8
                };
                let bytes = glib::Bytes::from_owned(art.pixels);
                let tex = gdk::MemoryTexture::new(art.width, art.height, fmt, &bytes, art.stride);
                self.art_cache.insert(art.url.clone(), tex);
                if self.open
                    && self.active_player().and_then(|p| p.art_url.as_deref())
                        == Some(art.url.as_str())
                {
                    self.draw_art(w, Some(&art.url), &sender);
                }
            }
            MediaMsg::ArtFailed(url) => {
                self.art_inflight.remove(&url);
            }
        }
    }
}

impl MediaPanel {
    fn active_player(&self) -> Option<&Media> {
        if let Some(bus) = self.picked.as_deref()
            && let Some(p) = self.players.iter().find(|p| p.bus_name == bus)
        {
            return Some(p);
        }
        self.players
            .iter()
            .find(|p| p.playing)
            .or_else(|| self.players.first())
    }

    fn close(&mut self, window: &gtk::Window, w: &MediaWidgets) {
        self.open = false;
        self.stop_timer();
        self.sync_window(window, w);
    }

    fn sync_window(&self, window: &gtk::Window, w: &MediaWidgets) {
        if window.is_visible() != self.open {
            window.set_visible(self.open);
            set_class(&w.card, "shown", self.open);
        }
    }

    fn sync_timer(&mut self, sender: &ComponentSender<Self>) {
        let should_tick = self.open && self.active_player().is_some_and(|p| p.playing);
        if should_tick && self.pos_timer.is_none() {
            let tx = sender.input_sender().clone();
            self.pos_timer = Some(glib::timeout_add_local(Duration::from_secs(1), move || {
                tx.emit(MediaMsg::PositionTick);
                glib::ControlFlow::Continue
            }));
        } else if !should_tick {
            self.stop_timer();
        }
    }

    fn stop_timer(&mut self) {
        if let Some(id) = self.pos_timer.take() {
            id.remove();
        }
    }

    fn refresh_position(&self, sender: &ComponentSender<Self>) {
        if let Some(p) = self.active_player() {
            let tx = sender.input_sender().clone();
            activity::media_read_position(&p.bus_name, move |bus, pos| {
                tx.emit(MediaMsg::PositionLoaded(bus, pos));
            });
        }
    }

    fn render(&mut self, w: &MediaWidgets, sender: &ComponentSender<Self>) {
        let Some(player) = self.active_player().cloned() else {
            return;
        };

        // ---- Header player badge or switcher chips ----
        while let Some(child) = w.header_players.first_child() {
            w.header_players.remove(&child);
        }
        if self.players.len() <= 1 {
            let chip = gtk::Box::builder()
                .spacing(6)
                .valign(gtk::Align::Center)
                .css_classes(["med-source-pill"])
                .build();
            chip.append(&sym("music_note"));
            chip.append(
                &gtk::Label::builder()
                    .label(&player.identity)
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .build(),
            );
            w.header_players.append(&chip);
        } else {
            for p in &self.players {
                let is_cur = p.bus_name == player.bus_name;
                let btn = gtk::Button::builder()
                    .css_classes(["med-player-chip"])
                    .focusable(false)
                    .build();
                if is_cur {
                    btn.add_css_class("active");
                }
                let inner = gtk::Box::builder()
                    .spacing(5)
                    .valign(gtk::Align::Center)
                    .build();
                if p.playing {
                    inner.append(&sym("equalizer"));
                }
                inner.append(
                    &gtk::Label::builder()
                        .label(&p.identity)
                        .ellipsize(gtk::pango::EllipsizeMode::End)
                        .max_width_chars(14)
                        .build(),
                );
                btn.set_child(Some(&inner));
                let s = sender.clone();
                let bus = p.bus_name.clone();
                btn.connect_clicked(move |_| s.input(MediaMsg::PickPlayer(bus.clone())));
                w.header_players.append(&btn);
            }
        }

        w.raise_btn.set_visible(player.can_raise);
        if player.can_raise {
            w.raise_btn
                .set_tooltip_text(Some(&format!("Focus {}", player.identity)));
        }

        // ---- Art + track metadata ----
        self.draw_art(w, player.art_url.as_deref(), sender);
        w.title.set_label(&player.title);
        w.artist.set_label(&player.artist);
        w.artist.set_visible(!player.artist.is_empty());
        w.album.set_label(&player.album);
        w.album.set_visible(!player.album.is_empty());

        // ---- Seek bar ----
        self.draw_progress(w);

        // ---- Transport controls ----
        w.prev_btn.set_sensitive(player.can_go_previous);
        w.next_btn.set_sensitive(player.can_go_next);
        w.play_btn.set_sensitive(if player.playing {
            player.can_pause
        } else {
            player.can_play
        });
        w.play_icon.set_label(if player.playing {
            "pause"
        } else {
            "play_arrow"
        });
        set_class(&w.play_btn, "playing", player.playing);

        match player.shuffle {
            Some(on) => {
                w.shuffle_btn.set_visible(true);
                set_class(&w.shuffle_btn, "active", on);
            }
            None => w.shuffle_btn.set_visible(false),
        }

        match player.loop_status {
            Some(status) => {
                w.loop_btn.set_visible(true);
                w.loop_icon.set_label(match status {
                    LoopStatus::Track => "repeat_one",
                    _ => "repeat",
                });
                set_class(&w.loop_btn, "active", status != LoopStatus::None);
                w.loop_btn.set_tooltip_text(Some(match status {
                    LoopStatus::None => "Loop: off",
                    LoopStatus::Playlist => "Loop: playlist",
                    LoopStatus::Track => "Loop: track",
                }));
            }
            None => w.loop_btn.set_visible(false),
        }
    }

    fn draw_progress(&self, w: &MediaWidgets) {
        let Some(p) = self.active_player() else {
            w.seek_row.set_visible(false);
            return;
        };
        if p.length_us <= 0 {
            w.seek_row.set_visible(false);
            return;
        }
        w.seek_row.set_visible(true);
        let pos = self.position_us.clamp(0, p.length_us);
        w.pos_label.set_label(&format_time(pos));
        w.len_label.set_label(&format_time(p.length_us));
        w.seek_scale.set_sensitive(p.can_seek);

        self.updating_slider.set(true);
        w.seek_scale
            .set_range(0.0, p.length_us as f64 / 1_000_000.0);
        w.seek_scale.set_value(pos as f64 / 1_000_000.0);
        self.updating_slider.set(false);
    }

    fn draw_art(&mut self, w: &MediaWidgets, url: Option<&str>, sender: &ComponentSender<Self>) {
        let Some(url) = url else {
            w.art_pic.set_visible(false);
            w.art_fallback.set_visible(true);
            return;
        };
        if let Some(tex) = self.art_cache.get(url) {
            w.art_pic.set_paintable(Some(tex));
            w.art_pic.set_visible(true);
            w.art_fallback.set_visible(false);
            return;
        }
        w.art_pic.set_visible(false);
        w.art_fallback.set_visible(true);

        if self.art_inflight.insert(url.to_owned()) {
            let url_owned = url.to_owned();
            let tx = sender.input_sender().clone();
            thread::spawn(move || match fetch_and_decode_art(&url_owned) {
                Some(art) => tx.emit(MediaMsg::ArtReady(art)),
                None => tx.emit(MediaMsg::ArtFailed(url_owned)),
            });
        }
    }
}

fn fetch_and_decode_art(url: &str) -> Option<DecodedArt> {
    let local_path: PathBuf = if let Some(rest) = url.strip_prefix("file://") {
        PathBuf::from(percent_decode(rest))
    } else if url.starts_with("http://") || url.starts_with("https://") {
        let cache_dir = glib::user_cache_dir().join("cosmos-shell/media");
        let _ = fs::create_dir_all(&cache_dir);
        let file = cache_dir.join(format!("{:016x}.img", fnv1a(url)));
        if !file.is_file() {
            let tmp = cache_dir.join(format!("{:016x}.tmp", fnv1a(url)));
            let ok = Command::new("curl")
                .args([
                    "-fsSL",
                    "--max-time",
                    "5",
                    "--max-filesize",
                    "5242880",
                    "-o",
                    &tmp.to_string_lossy(),
                    url,
                ])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success());
            if !ok {
                let _ = fs::remove_file(&tmp);
                return None;
            }
            let _ = fs::rename(&tmp, &file);
        }
        file
    } else if Path::new(url).is_file() {
        PathBuf::from(url)
    } else {
        return None;
    };

    let target = ART_SIZE * 2;
    let (dw, dh) = cover_square_size(&local_path, target);
    let pb = gdk_pixbuf::Pixbuf::from_file_at_scale(&local_path, dw, dh, true).ok()?;
    Some(DecodedArt {
        url: url.to_owned(),
        width: pb.width(),
        height: pb.height(),
        stride: pb.rowstride() as usize,
        has_alpha: pb.has_alpha(),
        pixels: pb.read_pixel_bytes().to_vec(),
    })
}

fn cover_square_size(path: &Path, target: i32) -> (i32, i32) {
    if let Some((_, ow, oh)) = gdk_pixbuf::Pixbuf::file_info(path)
        && ow > 0
        && oh > 0
    {
        let scale = (target as f64 / ow as f64).max(target as f64 / oh as f64);
        let w = ((ow as f64 * scale).ceil() as i32).clamp(target, 512);
        let h = ((oh as f64 * scale).ceil() as i32).clamp(target, 512);
        return (w, h);
    }
    (target, target)
}

fn fnv1a(s: &str) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in s.bytes() {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3])
            && let Ok(b) = u8::from_str_radix(hex, 16)
        {
            out.push(b);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn format_time(us: i64) -> String {
    let secs = (us / 1_000_000).max(0);
    let h = secs / 3600;
    let m = (secs % 3600) / 60;
    let s = secs % 60;
    if h > 0 {
        format!("{h}:{m:02}:{s:02}")
    } else {
        format!("{m}:{s:02}")
    }
}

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
    let btn = gtk::Button::builder()
        .css_classes(classes)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .focusable(false)
        .build();
    btn.set_child(Some(&sym(icon)));
    btn
}

fn set_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_media_time() {
        assert_eq!(format_time(0), "0:00");
        assert_eq!(format_time(95_000_000), "1:35");
        assert_eq!(format_time(3_661_000_000), "1:01:01");
    }

    #[test]
    fn decodes_file_uris() {
        assert_eq!(
            percent_decode("/tmp/my%20album%2Fart.png"),
            "/tmp/my album/art.png"
        );
    }
}
