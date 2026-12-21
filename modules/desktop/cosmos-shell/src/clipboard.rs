//! Material 3 Expressive clipboard history (`cosmos-shell clipboard` / Mod+Ctrl+V):
//! - Lists `cliphist` entries asynchronously on open, with cached background thumbnail decoding for images.
//! - Live search, ↑/↓/Tab/Ctrl+J/K navigation, Enter or click copies back via `wl-copy`, Delete or the trash
//!   button removes an entry, and Clear all wipes history.

use std::collections::HashMap;
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::thread;

use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::gtk::gdk_pixbuf;
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, glib};
use relm4::{Component, ComponentParts, ComponentSender};

const MAX_VISIBLE_ROWS: usize = 50;
const MAX_THUMBS: usize = 30;

#[derive(Debug, Clone)]
pub struct ClipEntry {
    id: String,
    body: String,
    line: String,
    is_image: bool,
}

#[derive(Debug)]
pub struct ClipThumb {
    id: String,
    width: i32,
    height: i32,
    stride: usize,
    has_alpha: bool,
    pixels: Vec<u8>,
}

#[derive(Debug)]
pub enum ClipboardMsg {
    Toggle,
    Close,
    Loaded(Vec<ClipEntry>),
    ThumbReady(ClipThumb),
    QueryChanged(String),
    Move(isize),
    Select(usize),
    Copy(usize),
    CopySelected,
    Delete(usize),
    DeleteSelected,
    ClearAll,
}

pub struct Clipboard {
    open: bool,
    loading: bool,
    entries: Vec<ClipEntry>,
    filtered: Vec<usize>,
    query: String,
    selected: usize,
    thumbs: HashMap<String, gdk::MemoryTexture>,
}

pub struct ClipboardWidgets {
    card: gtk::Box,
    status: gtk::Label,
    clear_btn: gtk::Button,
    entry: gtk::Entry,
    scroll: gtk::ScrolledWindow,
    list: gtk::Box,
    rows: Vec<gtk::Box>,
    pictures: HashMap<String, gtk::Picture>,
    empty: gtk::Label,
}

impl Component for Clipboard {
    type CommandOutput = ();
    type Input = ClipboardMsg;
    type Output = ();
    type Init = ();
    type Root = gtk::Window;
    type Widgets = ClipboardWidgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder()
            .css_classes(["cosmos-overlay", "cosmos-clipboard"])
            .build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-clipboard"));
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
            .valign(gtk::Align::Start)
            .margin_top(110)
            .width_request(620)
            .css_classes(["overlay-card"])
            .build();

        let header = gtk::Box::builder()
            .spacing(10)
            .valign(gtk::Align::Center)
            .build();
        let title = gtk::Label::builder()
            .label("Clipboard")
            .css_classes(["overlay-title"])
            .xalign(0.0)
            .hexpand(true)
            .build();
        let status = gtk::Label::builder()
            .css_classes(["overlay-pill"])
            .valign(gtk::Align::Center)
            .build();
        let clear_btn = gtk::Button::builder()
            .label("Clear all")
            .css_classes(["overlay-action-btn"])
            .valign(gtk::Align::Center)
            .focusable(false)
            .visible(false)
            .build();
        let s = sender.clone();
        clear_btn.connect_clicked(move |_| s.input(ClipboardMsg::ClearAll));
        header.append(&title);
        header.append(&status);
        header.append(&clear_btn);

        let search_box = gtk::Box::builder()
            .spacing(10)
            .valign(gtk::Align::Center)
            .css_classes(["search-pill"])
            .build();
        let search_icon = sym("content_paste_search");
        search_icon.add_css_class("search-icon");
        let entry = gtk::Entry::builder()
            .hexpand(true)
            .placeholder_text("Search clipboard history")
            .css_classes(["search-entry"])
            .build();
        let s = sender.clone();
        entry.connect_changed(move |e| s.input(ClipboardMsg::QueryChanged(e.text().to_string())));
        let s = sender.clone();
        entry.connect_activate(move |_| s.input(ClipboardMsg::CopySelected));
        search_box.append(&search_icon);
        search_box.append(&entry);

        let list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(4)
            .css_classes(["overlay-list"])
            .build();
        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(420)
            .child(&list)
            .build();

        let empty = gtk::Label::builder()
            .label("Nothing copied yet")
            .halign(gtk::Align::Center)
            .margin_top(20)
            .margin_bottom(20)
            .css_classes(["overlay-empty"])
            .visible(false)
            .build();

        let hint = gtk::Label::builder()
            .label("↑↓ select  ·  ⏎ copy  ·  Del remove  ·  Esc close")
            .xalign(1.0)
            .css_classes(["overlay-hint"])
            .build();

        card.append(&header);
        card.append(&search_box);
        card.append(&scroll);
        card.append(&empty);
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
        outside.connect_released(move |_, _, _, _| s.input(ClipboardMsg::Close));
        window.add_controller(outside);

        // Capture navigation and Delete keys ahead of the Entry.
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let s = sender.clone();
        let entry_ref = entry.clone();
        keys.connect_key_pressed(move |_, key, _, mods| {
            let ctrl = mods.contains(gdk::ModifierType::CONTROL_MASK);
            let msg = match key {
                gdk::Key::Escape => ClipboardMsg::Close,
                gdk::Key::Up | gdk::Key::ISO_Left_Tab => ClipboardMsg::Move(-1),
                gdk::Key::Down | gdk::Key::Tab => ClipboardMsg::Move(1),
                gdk::Key::Page_Up => ClipboardMsg::Move(-8),
                gdk::Key::Page_Down => ClipboardMsg::Move(8),
                gdk::Key::j | gdk::Key::n if ctrl => ClipboardMsg::Move(1),
                gdk::Key::k | gdk::Key::p if ctrl => ClipboardMsg::Move(-1),
                gdk::Key::Delete
                    if entry_ref.position() as usize == entry_ref.text().chars().count() =>
                {
                    ClipboardMsg::DeleteSelected
                }
                _ => return glib::Propagation::Proceed,
            };
            s.input(msg);
            glib::Propagation::Stop
        });
        window.add_controller(keys);

        let model = Clipboard {
            open: false,
            loading: false,
            entries: Vec::new(),
            filtered: Vec::new(),
            query: String::new(),
            selected: 0,
            thumbs: HashMap::new(),
        };
        let widgets = ClipboardWidgets {
            card,
            status,
            clear_btn,
            entry,
            scroll,
            list,
            rows: Vec::new(),
            pictures: HashMap::new(),
            empty,
        };
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        w: &mut ClipboardWidgets,
        msg: ClipboardMsg,
        sender: ComponentSender<Self>,
        window: &Self::Root,
    ) {
        match msg {
            ClipboardMsg::Toggle => {
                if self.open {
                    self.close(window, w);
                } else {
                    self.open = true;
                    self.loading = true;
                    self.query.clear();
                    self.selected = 0;
                    w.entry.set_text("");
                    self.sync_window(window, w);
                    self.rebuild_list(w, &sender);
                    w.entry.grab_focus();
                    let tx = sender.input_sender().clone();
                    thread::spawn(move || {
                        tx.emit(ClipboardMsg::Loaded(list_cliphist()));
                    });
                }
            }
            ClipboardMsg::Close => self.close(window, w),
            ClipboardMsg::Loaded(entries) => {
                self.loading = false;
                self.entries = entries;
                self.recompute_filtered();
                self.selected = 0;
                self.rebuild_list(w, &sender);
                self.queue_missing_thumbs(&sender);
            }
            ClipboardMsg::ThumbReady(thumb) => {
                let fmt = if thumb.has_alpha {
                    gdk::MemoryFormat::R8g8b8a8
                } else {
                    gdk::MemoryFormat::R8g8b8
                };
                let bytes = glib::Bytes::from_owned(thumb.pixels);
                let tex =
                    gdk::MemoryTexture::new(thumb.width, thumb.height, fmt, &bytes, thumb.stride);
                if let Some(pic) = w.pictures.get(&thumb.id) {
                    pic.set_paintable(Some(&tex));
                }
                self.thumbs.insert(thumb.id, tex);
            }
            ClipboardMsg::QueryChanged(q) => {
                if !self.open {
                    return;
                }
                self.query = q;
                self.selected = 0;
                self.recompute_filtered();
                self.rebuild_list(w, &sender);
            }
            ClipboardMsg::Move(delta) => {
                let n = self.filtered.len();
                if n == 0 {
                    return;
                }
                self.selected = (self.selected as isize + delta).rem_euclid(n as isize) as usize;
                self.sync_selection(w);
            }
            ClipboardMsg::Select(i) => {
                if i < self.filtered.len() && self.selected != i {
                    self.selected = i;
                    self.sync_selection(w);
                }
            }
            ClipboardMsg::CopySelected => {
                if let Some(&idx) = self.filtered.get(self.selected) {
                    copy_entry(self.entries[idx].id.clone());
                    self.close(window, w);
                }
            }
            ClipboardMsg::Copy(i) => {
                if let Some(&idx) = self.filtered.get(i) {
                    copy_entry(self.entries[idx].id.clone());
                    self.close(window, w);
                }
            }
            ClipboardMsg::DeleteSelected => {
                self.remove_filtered_index(self.selected, w, &sender);
            }
            ClipboardMsg::Delete(i) => {
                self.remove_filtered_index(i, w, &sender);
            }
            ClipboardMsg::ClearAll => {
                crate::spawn_detached(&["cliphist", "wipe"]);
                self.entries.clear();
                self.filtered.clear();
                self.thumbs.clear();
                self.selected = 0;
                self.rebuild_list(w, &sender);
            }
        }
    }
}

impl Clipboard {
    fn close(&mut self, window: &gtk::Window, w: &ClipboardWidgets) {
        self.open = false;
        self.sync_window(window, w);
    }

    fn sync_window(&self, window: &gtk::Window, w: &ClipboardWidgets) {
        if window.is_visible() != self.open {
            window.set_visible(self.open);
            set_class(&w.card, "shown", self.open);
        }
    }

    fn recompute_filtered(&mut self) {
        let q = self.query.trim().to_lowercase();
        self.filtered = self
            .entries
            .iter()
            .enumerate()
            .filter(|(_, e)| {
                if q.is_empty() {
                    true
                } else {
                    !e.is_image && e.body.to_lowercase().contains(&q)
                }
            })
            .take(MAX_VISIBLE_ROWS)
            .map(|(idx, _)| idx)
            .collect();
    }

    fn remove_filtered_index(
        &mut self,
        vis_idx: usize,
        w: &mut ClipboardWidgets,
        sender: &ComponentSender<Self>,
    ) {
        let Some(&entry_idx) = self.filtered.get(vis_idx) else {
            return;
        };
        let entry = self.entries.remove(entry_idx);
        delete_entry(entry.line);
        self.recompute_filtered();
        if !self.filtered.is_empty() {
            self.selected = vis_idx.min(self.filtered.len() - 1);
        } else {
            self.selected = 0;
        }
        self.rebuild_list(w, sender);
    }

    fn rebuild_list(&self, w: &mut ClipboardWidgets, sender: &ComponentSender<Self>) {
        while let Some(child) = w.list.first_child() {
            w.list.remove(&child);
        }
        w.rows.clear();
        w.pictures.clear();

        w.status
            .set_label(&format!("{} / {}", self.filtered.len(), self.entries.len()));
        w.clear_btn.set_visible(!self.entries.is_empty());

        let is_empty = self.filtered.is_empty();
        w.empty.set_visible(is_empty);
        w.scroll.set_visible(!is_empty);
        if is_empty {
            w.empty.set_label(if self.loading {
                "Loading…"
            } else if self.entries.is_empty() {
                "Nothing copied yet"
            } else {
                "No matching entries"
            });
            return;
        }

        for (i, &entry_idx) in self.filtered.iter().enumerate() {
            let entry = &self.entries[entry_idx];
            let wrap = gtk::Box::builder()
                .spacing(6)
                .valign(gtk::Align::Center)
                .css_classes(["clip-row-wrap"])
                .build();
            if i == self.selected {
                wrap.add_css_class("selected");
            }

            let btn = gtk::Button::builder()
                .hexpand(true)
                .focusable(false)
                .css_classes(["overlay-row", "clip-row"])
                .build();
            if i == self.selected {
                btn.add_css_class("selected");
            }

            let inner = gtk::Box::builder()
                .spacing(12)
                .valign(gtk::Align::Center)
                .build();

            if entry.is_image {
                let frame = gtk::Box::builder()
                    .overflow(gtk::Overflow::Hidden)
                    .css_classes(["clip-thumb-frame"])
                    .build();
                let overlay = gtk::Overlay::new();
                let spacer = gtk::Box::builder()
                    .width_request(112)
                    .height_request(64)
                    .build();
                let pic = gtk::Picture::builder()
                    .content_fit(gtk::ContentFit::Cover)
                    .can_shrink(true)
                    .hexpand(true)
                    .vexpand(true)
                    .halign(gtk::Align::Fill)
                    .valign(gtk::Align::Fill)
                    .build();
                if let Some(tex) = self.thumbs.get(&entry.id) {
                    pic.set_paintable(Some(tex));
                }
                overlay.set_child(Some(&spacer));
                overlay.add_overlay(&pic);
                frame.append(&overlay);
                inner.append(&frame);
                w.pictures.insert(entry.id.clone(), pic);

                let meta = entry
                    .body
                    .trim_start_matches("[[ binary data ")
                    .trim_end_matches(" ]]");
                inner.append(
                    &gtk::Label::builder()
                        .label(meta)
                        .xalign(0.0)
                        .hexpand(true)
                        .ellipsize(gtk::pango::EllipsizeMode::End)
                        .css_classes(["row-sub"])
                        .build(),
                );
            } else {
                let single_line: String =
                    entry.body.split_whitespace().collect::<Vec<_>>().join(" ");
                inner.append(
                    &gtk::Label::builder()
                        .label(&single_line)
                        .xalign(0.0)
                        .hexpand(true)
                        .ellipsize(gtk::pango::EllipsizeMode::End)
                        .css_classes(["row-title"])
                        .build(),
                );
            }
            btn.set_child(Some(&inner));

            let s = sender.clone();
            btn.connect_clicked(move |_| s.input(ClipboardMsg::Copy(i)));
            let hover = gtk::EventControllerMotion::new();
            let s = sender.clone();
            hover.connect_enter(move |_, _, _| s.input(ClipboardMsg::Select(i)));
            btn.add_controller(hover);

            let del = gtk::Button::builder()
                .child(&sym("delete"))
                .valign(gtk::Align::Center)
                .focusable(false)
                .tooltip_text("Remove entry")
                .css_classes(["clip-del-btn"])
                .build();
            let s = sender.clone();
            del.connect_clicked(move |_| s.input(ClipboardMsg::Delete(i)));

            wrap.append(&btn);
            wrap.append(&del);
            w.list.append(&wrap);
            w.rows.push(wrap);
        }

        w.scroll.vadjustment().set_value(0.0);
    }

    fn sync_selection(&self, w: &ClipboardWidgets) {
        for (i, wrap) in w.rows.iter().enumerate() {
            let on = i == self.selected;
            set_class(wrap, "selected", on);
            if let Some(btn) = wrap.first_child() {
                set_class(&btn, "selected", on);
            }
        }
        if let Some(row) = w.rows.get(self.selected) {
            let adj = w.scroll.vadjustment();
            if let Some(pt) = row.compute_point(&w.list, &gtk::graphene::Point::zero()) {
                let y = pt.y() as f64;
                let h = row.height() as f64;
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
        let missing: Vec<String> = self
            .entries
            .iter()
            .filter(|e| e.is_image && !self.thumbs.contains_key(&e.id))
            .take(MAX_THUMBS)
            .map(|e| e.id.clone())
            .collect();
        if missing.is_empty() {
            return;
        }
        let cache_dir = glib::user_cache_dir().join("cosmos-shell/clipboard");
        let tx = sender.input_sender().clone();
        thread::spawn(move || {
            let _ = fs::create_dir_all(&cache_dir);
            for id in missing {
                let file: PathBuf = cache_dir.join(format!("{id}.png"));
                if !file.is_file() {
                    let Ok(out) = Command::new("cliphist").args(["decode", &id]).output() else {
                        continue;
                    };
                    if !out.status.success() || out.stdout.is_empty() {
                        continue;
                    }
                    if fs::write(&file, &out.stdout).is_err() {
                        continue;
                    }
                }
                if let Ok(pb) = gdk_pixbuf::Pixbuf::from_file_at_scale(&file, 224, 128, true) {
                    tx.emit(ClipboardMsg::ThumbReady(ClipThumb {
                        id,
                        width: pb.width(),
                        height: pb.height(),
                        stride: pb.rowstride() as usize,
                        has_alpha: pb.has_alpha(),
                        pixels: pb.read_pixel_bytes().to_vec(),
                    }));
                }
            }
        });
    }
}

fn list_cliphist() -> Vec<ClipEntry> {
    let Ok(out) = Command::new("cliphist").arg("list").output() else {
        return Vec::new();
    };
    if !out.status.success() {
        return Vec::new();
    }
    let text = String::from_utf8_lossy(&out.stdout);
    text.lines()
        .filter_map(|line| {
            let (id, body) = line.split_once('\t')?;
            let is_image = body.starts_with("[[ binary data ")
                && [" png ", " jpg ", " jpeg ", " webp ", " bmp ", " gif "]
                    .iter()
                    .any(|ext| body.contains(ext));
            Some(ClipEntry {
                id: id.to_owned(),
                body: body.to_owned(),
                line: line.to_owned(),
                is_image,
            })
        })
        .collect()
}

fn copy_entry(id: String) {
    thread::spawn(move || {
        let Ok(out) = Command::new("cliphist").args(["decode", &id]).output() else {
            return;
        };
        if !out.status.success() {
            return;
        }
        if let Ok(mut child) = Command::new("wl-copy").stdin(Stdio::piped()).spawn() {
            if let Some(mut stdin) = child.stdin.take() {
                let _ = stdin.write_all(&out.stdout);
            }
            let _ = child.wait();
        }
    });
}

fn delete_entry(line: String) {
    thread::spawn(move || {
        if let Ok(mut child) = Command::new("cliphist")
            .arg("delete")
            .stdin(Stdio::piped())
            .spawn()
        {
            if let Some(mut stdin) = child.stdin.take() {
                let _ = stdin.write_all(line.as_bytes());
            }
            let _ = child.wait();
        }
    });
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

fn set_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}
