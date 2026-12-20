//! Material 3 Expressive wallpaper picker (`cosmos-shell wallpaper` / Mod+Shift+W / `wallpaper`):
//! - 3-column thumbnail grid of `/Cosmos/modules/desktop/wallpapers` (falling back to `$XDG_DATA_HOME/wallpapers`).
//! - Async background thumbnail decoding (cached in memory across opens) and live M3 palette swatch preview from
//!   each image's build-time `.palette.json`.
//! - Arrow keys or hover select, Enter or click runs `wallpaper <path>`, Esc or click outside closes.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::thread;

use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::gtk::gdk_pixbuf;
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, glib};
use relm4::{Component, ComponentParts, ComponentSender};

const REPO_WALLPAPERS: &str = "/Cosmos/modules/desktop/wallpapers";
const COLUMNS: usize = 3;
const THUMB_W: i32 = 228;
const THUMB_H: i32 = 128;

#[derive(Debug, Clone)]
struct WallpaperEntry {
    path: PathBuf,
    display_name: String,
    swatches: Vec<(f64, f64, f64)>,
}

#[derive(Debug)]
pub struct DecodedThumb {
    path: PathBuf,
    width: i32,
    height: i32,
    stride: usize,
    has_alpha: bool,
    pixels: Vec<u8>,
}

#[derive(Debug)]
pub enum WallpaperMsg {
    Toggle,
    Close,
    Move(isize),
    Select(usize),
    Apply(usize),
    ApplySelected,
    ThumbReady(DecodedThumb),
}

pub struct WallpaperPicker {
    open: bool,
    entries: Vec<WallpaperEntry>,
    current: Option<PathBuf>,
    selected: usize,
    thumbs: HashMap<PathBuf, gdk::MemoryTexture>,
}

pub struct WallpaperWidgets {
    card: gtk::Box,
    status: gtk::Label,
    scroll: gtk::ScrolledWindow,
    grid: gtk::Grid,
    tiles: Vec<gtk::Button>,
    pictures: HashMap<PathBuf, gtk::Picture>,
}

impl Component for WallpaperPicker {
    type CommandOutput = ();
    type Input = WallpaperMsg;
    type Output = ();
    type Init = ();
    type Root = gtk::Window;
    type Widgets = WallpaperWidgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder()
            .css_classes(["cosmos-overlay", "cosmos-wallpaper"])
            .build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-wallpaper"));
        window.set_layer(Layer::Overlay);
        for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
            window.set_anchor(edge, true);
        }
        window.set_exclusive_zone(-1);
        window.set_keyboard_mode(KeyboardMode::Exclusive);

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(14)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .css_classes(["overlay-card", "wp-card"])
            .build();

        let header = gtk::Box::builder()
            .spacing(12)
            .valign(gtk::Align::Center)
            .build();
        let title = gtk::Label::builder()
            .label("Wallpaper")
            .css_classes(["overlay-title"])
            .xalign(0.0)
            .hexpand(true)
            .build();
        let status = gtk::Label::builder()
            .css_classes(["overlay-pill"])
            .valign(gtk::Align::Center)
            .build();
        header.append(&title);
        header.append(&status);

        let grid = gtk::Grid::builder()
            .row_spacing(12)
            .column_spacing(12)
            .column_homogeneous(true)
            .margin_top(2)
            .margin_bottom(2)
            .margin_start(2)
            .margin_end(2)
            .build();
        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_width(true)
            .propagate_natural_height(true)
            .max_content_height(560)
            .child(&grid)
            .build();

        let hint = gtk::Label::builder()
            .label("←↑↓→ select  ·  ⏎ set  ·  Esc close")
            .xalign(1.0)
            .css_classes(["overlay-hint"])
            .build();

        card.append(&header);
        card.append(&scroll);
        card.append(&hint);
        window.set_child(Some(&card));

        // Click outside closes.
        let swallow = gtk::GestureClick::new();
        swallow.connect_pressed(|g, _, _, _| {
            g.set_state(gtk::EventSequenceState::Claimed);
        });
        card.add_controller(swallow);
        let outside = gtk::GestureClick::new();
        let s = sender.clone();
        outside.connect_released(move |_, _, _, _| s.input(WallpaperMsg::Close));
        window.add_controller(outside);

        // Keyboard navigation in capture phase.
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let s = sender.clone();
        keys.connect_key_pressed(move |_, key, _, _| {
            let msg = match key {
                gdk::Key::Escape => WallpaperMsg::Close,
                gdk::Key::Left | gdk::Key::h | gdk::Key::ISO_Left_Tab => WallpaperMsg::Move(-1),
                gdk::Key::Right | gdk::Key::l | gdk::Key::Tab => WallpaperMsg::Move(1),
                gdk::Key::Up | gdk::Key::k => WallpaperMsg::Move(-(COLUMNS as isize)),
                gdk::Key::Down | gdk::Key::j => WallpaperMsg::Move(COLUMNS as isize),
                gdk::Key::Return | gdk::Key::KP_Enter | gdk::Key::space => {
                    WallpaperMsg::ApplySelected
                }
                _ => return glib::Propagation::Proceed,
            };
            s.input(msg);
            glib::Propagation::Stop
        });
        window.add_controller(keys);

        let model = WallpaperPicker {
            open: false,
            entries: Vec::new(),
            current: None,
            selected: 0,
            thumbs: HashMap::new(),
        };
        let widgets = WallpaperWidgets {
            card,
            status,
            scroll,
            grid,
            tiles: Vec::new(),
            pictures: HashMap::new(),
        };
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        w: &mut WallpaperWidgets,
        msg: WallpaperMsg,
        sender: ComponentSender<Self>,
        window: &Self::Root,
    ) {
        match msg {
            WallpaperMsg::Toggle => {
                if self.open {
                    self.close(window, w);
                } else {
                    self.open = true;
                    self.current = read_current_wallpaper();
                    self.entries = scan_wallpapers();
                    self.selected = self
                        .current
                        .as_ref()
                        .and_then(|cur| self.entries.iter().position(|e| &e.path == cur))
                        .unwrap_or(0);
                    self.rebuild_grid(w, &sender);
                    self.sync_window(window, w);
                    self.queue_missing_thumbs(&sender);
                }
            }
            WallpaperMsg::Close => self.close(window, w),
            WallpaperMsg::Move(delta) => {
                let n = self.entries.len();
                if n == 0 {
                    return;
                }
                self.selected = (self.selected as isize + delta).rem_euclid(n as isize) as usize;
                self.sync_selection(w);
            }
            WallpaperMsg::Select(i) => {
                if i < self.entries.len() && self.selected != i {
                    self.selected = i;
                    self.sync_selection(w);
                }
            }
            WallpaperMsg::ApplySelected => {
                if self.selected < self.entries.len() {
                    let path = self.entries[self.selected].path.clone();
                    apply_wallpaper(&path);
                    self.close(window, w);
                }
            }
            WallpaperMsg::Apply(i) => {
                if let Some(entry) = self.entries.get(i) {
                    apply_wallpaper(&entry.path);
                    self.close(window, w);
                }
            }
            WallpaperMsg::ThumbReady(thumb) => {
                let fmt = if thumb.has_alpha {
                    gdk::MemoryFormat::R8g8b8a8
                } else {
                    gdk::MemoryFormat::R8g8b8
                };
                let bytes = glib::Bytes::from_owned(thumb.pixels);
                let tex =
                    gdk::MemoryTexture::new(thumb.width, thumb.height, fmt, &bytes, thumb.stride);
                if let Some(pic) = w.pictures.get(&thumb.path) {
                    pic.set_paintable(Some(&tex));
                }
                self.thumbs.insert(thumb.path, tex);
            }
        }
    }
}

impl WallpaperPicker {
    fn close(&mut self, window: &gtk::Window, w: &WallpaperWidgets) {
        self.open = false;
        self.sync_window(window, w);
    }

    fn sync_window(&self, window: &gtk::Window, w: &WallpaperWidgets) {
        if window.is_visible() != self.open {
            window.set_visible(self.open);
            set_class(&w.card, "shown", self.open);
        }
    }

    fn rebuild_grid(&self, w: &mut WallpaperWidgets, sender: &ComponentSender<Self>) {
        while let Some(child) = w.grid.first_child() {
            w.grid.remove(&child);
        }
        w.tiles.clear();
        w.pictures.clear();

        w.status
            .set_label(&format!("{} images", self.entries.len()));

        for (i, entry) in self.entries.iter().enumerate() {
            let active = self.current.as_ref() == Some(&entry.path);
            let tile = gtk::Button::builder()
                .css_classes(["wp-tile"])
                .focusable(false)
                .build();
            if i == self.selected {
                tile.add_css_class("selected");
            }
            if active {
                tile.add_css_class("active");
            }

            let inner = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(8)
                .build();

            let overlay = gtk::Overlay::new();
            let frame = gtk::Box::builder()
                .overflow(gtk::Overflow::Hidden)
                .width_request(THUMB_W)
                .height_request(THUMB_H)
                .css_classes(["wp-thumb-frame"])
                .build();
            let pic = gtk::Picture::builder()
                .width_request(THUMB_W)
                .height_request(THUMB_H)
                .content_fit(gtk::ContentFit::Cover)
                .can_shrink(true)
                .build();
            if let Some(tex) = self.thumbs.get(&entry.path) {
                pic.set_paintable(Some(tex));
            }
            frame.append(&pic);
            overlay.set_child(Some(&frame));

            if active {
                let badge = gtk::Label::builder()
                    .label("Active")
                    .halign(gtk::Align::End)
                    .valign(gtk::Align::Start)
                    .margin_top(6)
                    .margin_end(6)
                    .css_classes(["wp-active-badge"])
                    .build();
                overlay.add_overlay(&badge);
            }

            let meta = gtk::Box::builder()
                .spacing(8)
                .valign(gtk::Align::Center)
                .margin_start(4)
                .margin_end(4)
                .build();
            let name = gtk::Label::builder()
                .label(&entry.display_name)
                .xalign(0.0)
                .hexpand(true)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["wp-name"])
                .build();
            meta.append(&name);

            if !entry.swatches.is_empty() {
                meta.append(&swatch_strip(entry.swatches.clone()));
            } else {
                meta.append(
                    &gtk::Label::builder()
                        .label("New")
                        .css_classes(["wp-new-tag"])
                        .build(),
                );
            }

            inner.append(&overlay);
            inner.append(&meta);
            tile.set_child(Some(&inner));

            let s = sender.clone();
            tile.connect_clicked(move |_| s.input(WallpaperMsg::Apply(i)));
            let hover = gtk::EventControllerMotion::new();
            let s = sender.clone();
            hover.connect_enter(move |_, _, _| s.input(WallpaperMsg::Select(i)));
            tile.add_controller(hover);

            let col = (i % COLUMNS) as i32;
            let row = (i / COLUMNS) as i32;
            w.grid.attach(&tile, col, row, 1, 1);
            w.tiles.push(tile);
            w.pictures.insert(entry.path.clone(), pic);
        }
    }

    fn sync_selection(&self, w: &WallpaperWidgets) {
        for (i, tile) in w.tiles.iter().enumerate() {
            set_class(tile, "selected", i == self.selected);
        }
        if let Some(tile) = w.tiles.get(self.selected) {
            let adj = w.scroll.vadjustment();
            if let Some(pt) = tile.compute_point(&w.grid, &gtk::graphene::Point::zero()) {
                let y = pt.y() as f64;
                let h = tile.height() as f64;
                let top = adj.value();
                let page = adj.page_size();
                if y < top {
                    adj.set_value(y);
                } else if y + h > top + page {
                    adj.set_value((y + h - page).max(0.0));
                }
            }
        }
    }

    fn queue_missing_thumbs(&self, sender: &ComponentSender<Self>) {
        let missing: Vec<PathBuf> = self
            .entries
            .iter()
            .filter(|e| !self.thumbs.contains_key(&e.path))
            .map(|e| e.path.clone())
            .collect();
        if missing.is_empty() {
            return;
        }
        let tx = sender.input_sender().clone();
        thread::spawn(move || {
            for path in missing {
                if let Ok(pb) =
                    gdk_pixbuf::Pixbuf::from_file_at_scale(&path, THUMB_W * 2, THUMB_H * 2, true)
                {
                    let width = pb.width();
                    let height = pb.height();
                    let stride = pb.rowstride() as usize;
                    let has_alpha = pb.has_alpha();
                    let pixels = pb.read_pixel_bytes().to_vec();
                    tx.emit(WallpaperMsg::ThumbReady(DecodedThumb {
                        path,
                        width,
                        height,
                        stride,
                        has_alpha,
                        pixels,
                    }));
                }
            }
        });
    }
}

fn apply_wallpaper(path: &Path) {
    let p = path.to_string_lossy();
    crate::spawn_detached(&["wallpaper", &p]);
}

fn read_current_wallpaper() -> Option<PathBuf> {
    let text = fs::read_to_string(glib::user_state_dir().join("theme/current")).ok()?;
    let trimmed = text.trim();
    (!trimmed.is_empty()).then(|| PathBuf::from(trimmed))
}

fn scan_wallpapers() -> Vec<WallpaperEntry> {
    let repo = Path::new(REPO_WALLPAPERS);
    let library = glib::user_data_dir().join("wallpapers");
    let dir = if repo.is_dir() {
        repo.to_path_buf()
    } else {
        library.clone()
    };

    let Ok(entries) = fs::read_dir(&dir) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let ext = path
            .extension()
            .and_then(|e| e.to_str())
            .map(str::to_ascii_lowercase)
            .unwrap_or_default();
        if !matches!(ext.as_str(), "png" | "jpg" | "jpeg" | "webp") {
            continue;
        }
        let file_name = entry.file_name().to_string_lossy().into_owned();
        let display_name = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or(&file_name)
            .replace(['_', '-'], " ");
        let palette_path = library.join(format!("{file_name}.palette.json"));
        let swatches = read_palette_swatches(&palette_path);
        out.push(WallpaperEntry {
            path,
            display_name,
            swatches,
        });
    }
    out.sort_by(|a, b| {
        a.display_name
            .to_lowercase()
            .cmp(&b.display_name.to_lowercase())
    });
    out
}

/// Reads 5 expressive Material 3 role colours from a cached `.palette.json`.
fn read_palette_swatches(path: &Path) -> Vec<(f64, f64, f64)> {
    let Ok(text) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let Ok(val) = serde_json::from_str::<serde_json::Value>(&text) else {
        return Vec::new();
    };
    let roles = [
        "primary",
        "secondary",
        "tertiary",
        "primary_container",
        "surface_container_highest",
    ];
    roles
        .into_iter()
        .filter_map(|r| val["colors"][r]["dark"]["color"].as_str())
        .filter_map(parse_hex_rgb)
        .collect()
}

fn parse_hex_rgb(hex: &str) -> Option<(f64, f64, f64)> {
    let h = hex.strip_prefix('#')?;
    if h.len() != 6 {
        return None;
    }
    let r = u8::from_str_radix(&h[0..2], 16).ok()? as f64 / 255.0;
    let g = u8::from_str_radix(&h[2..4], 16).ok()? as f64 / 255.0;
    let b = u8::from_str_radix(&h[4..6], 16).ok()? as f64 / 255.0;
    Some((r, g, b))
}

fn swatch_strip(colors: Vec<(f64, f64, f64)>) -> gtk::DrawingArea {
    let count = colors.len() as i32;
    let area = gtk::DrawingArea::builder()
        .content_width(count * 12 - 2)
        .content_height(10)
        .valign(gtk::Align::Center)
        .build();
    area.set_draw_func(move |_, cr, _, h| {
        let r = 4.5;
        let cy = h as f64 / 2.0;
        for (i, &(red, green, blue)) in colors.iter().enumerate() {
            let cx = i as f64 * 12.0 + r;
            cr.arc(cx, cy, r, 0.0, std::f64::consts::TAU);
            cr.set_source_rgb(red, green, blue);
            let _ = cr.fill();
        }
    });
    area
}

fn set_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}
