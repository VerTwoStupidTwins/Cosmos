//! 2-in-1 stylus garage watcher and Material 3 Expressive Pen Menu:
//! - Watches `/dev/input/pen-garage` (`SW_PEN_INSERTED`) via `evtest` on convertible hosts; pulling the stylus out
//!   brings up the Pen Menu on the right screen edge, putting it back closes it.
//! - Never steals keyboard focus (`KeyboardMode::None`) and auto-dismisses after 5 seconds without pointer or stylus
//!   motion over the menu.
//! - Actions:
//!   - Note: creates a blank Excalidraw drawing in `~/Documents/Notes/_attachments/Excalidraw/` and opens it in Obsidian.
//!   - Paint: launches Krita in `app.slice`.
//!   - Snip: grabs a region with `slurp` + `grim` and opens it in `satty`.
//!   - Mark up screen: captures the screen with `grim` and opens fullscreen in `satty`.

use std::fs;
use std::io::{BufRead, BufReader};
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

use chrono::Local;
use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::gtk::prelude::*;
use relm4::gtk::{self, glib};
use relm4::{Component, ComponentParts, ComponentSender, Sender};

const DEVICE: &str = "/dev/input/pen-garage";
const IDLE_MS: u64 = 5_000;

#[derive(Debug)]
pub enum PenMsg {
    Toggle,
    GarageChanged(bool),
    Close,
    SetBattery(Option<u32>),
    ResetIdle,
    IdleTimeout,
    Note,
    Paint,
    Snip,
    MarkupScreen,
}

#[derive(Debug)]
pub enum PenOutput {
    VisibleChanged(bool),
}

pub struct PenMenu {
    open: bool,
    battery: Option<u32>,
    idle_timer: Option<glib::SourceId>,
}

pub struct PenWidgets {
    card: gtk::Box,
    status: gtk::Label,
}

impl PenMenu {
    /// Watches `/dev/input/pen-garage` off the UI thread on convertible hosts; emits `true` when the pen is pulled out.
    pub fn watch_garage<M: Send + 'static>(tx: Sender<M>, wrap: fn(bool) -> M) {
        if !crate::tablet::is_convertible() && !Path::new(DEVICE).exists() {
            return;
        }
        thread::spawn(move || {
            loop {
                if let Ok(status) = Command::new("evtest")
                    .args(["--query", DEVICE, "EV_SW", "SW_PEN_INSERTED"])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                {
                    // evtest --query exits 10 when inserted, 0 when pulled out.
                    tx.emit(wrap(status.code() == Some(0)));
                }

                if let Ok(mut child) = Command::new("evtest")
                    .arg(DEVICE)
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .spawn()
                {
                    if let Some(stdout) = child.stdout.take() {
                        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                            if line.contains("(SW_PEN_INSERTED), value 0") {
                                tx.emit(wrap(true));
                            } else if line.contains("(SW_PEN_INSERTED), value 1") {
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

    fn set_open(
        &mut self,
        open: bool,
        window: &gtk::Window,
        w: &PenWidgets,
        sender: &ComponentSender<Self>,
    ) {
        if self.open == open {
            if open {
                self.arm_idle(sender);
            }
            return;
        }
        self.open = open;
        window.set_visible(open);
        set_class(&w.card, "shown", open);
        let _ = sender.output(PenOutput::VisibleChanged(open));
        if open {
            self.arm_idle(sender);
        } else {
            self.cancel_idle();
        }
    }

    fn arm_idle(&mut self, sender: &ComponentSender<Self>) {
        self.cancel_idle();
        let tx = sender.input_sender().clone();
        self.idle_timer = Some(glib::timeout_add_local_once(
            Duration::from_millis(IDLE_MS),
            move || tx.emit(PenMsg::IdleTimeout),
        ));
    }

    fn cancel_idle(&mut self) {
        if let Some(id) = self.idle_timer.take() {
            id.remove();
        }
    }

    fn draw_battery(&self, w: &PenWidgets) {
        match self.battery {
            Some(pct) => {
                w.status.set_label(&format!("{pct}%"));
                set_class(&w.status, "low", pct <= 15);
            }
            None => {
                w.status.set_label("Stylus");
                w.status.remove_css_class("low");
            }
        }
    }
}

impl Component for PenMenu {
    type CommandOutput = ();
    type Input = PenMsg;
    type Output = PenOutput;
    type Init = ();
    type Root = gtk::Window;
    type Widgets = PenWidgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder().css_classes(["cosmos-pen"]).build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-pen"));
        window.set_layer(Layer::Overlay);
        window.set_anchor(Edge::Right, true);
        window.set_margin(Edge::Right, 12);
        window.set_exclusive_zone(-1);
        window.set_keyboard_mode(KeyboardMode::None);

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .width_request(308)
            .css_classes(["pen-card"])
            .build();

        let header = gtk::Box::builder()
            .spacing(10)
            .valign(gtk::Align::Center)
            .build();
        let title = gtk::Label::builder()
            .label("Pen")
            .xalign(0.0)
            .hexpand(true)
            .css_classes(["pen-title"])
            .build();
        let status = gtk::Label::builder()
            .label("Stylus")
            .valign(gtk::Align::Center)
            .css_classes(["pen-pill"])
            .build();
        header.append(&title);
        header.append(&status);
        card.append(&header);

        let actions = [
            (
                "edit_note",
                "Note",
                "New Excalidraw drawing in Notes",
                PenMsg::Note,
            ),
            ("brush", "Paint", "Open Krita", PenMsg::Paint),
            ("crop", "Snip", "Mark up a region", PenMsg::Snip),
            (
                "draw",
                "Mark up screen",
                "Draw over the whole screen",
                PenMsg::MarkupScreen,
            ),
        ];

        for (icon, label, hint, msg_kind) in actions {
            let btn = action_row(icon, label, hint);
            let s = sender.clone();
            btn.connect_clicked(move |_| {
                let m = match msg_kind {
                    PenMsg::Note => PenMsg::Note,
                    PenMsg::Paint => PenMsg::Paint,
                    PenMsg::Snip => PenMsg::Snip,
                    _ => PenMsg::MarkupScreen,
                };
                s.input(m);
            });
            card.append(&btn);
        }

        // Any pointer or stylus motion over the card resets the 5s auto-dismiss timer.
        let motion = gtk::EventControllerMotion::new();
        let s = sender.clone();
        motion.connect_enter(move |_, _, _| s.input(PenMsg::ResetIdle));
        let s = sender.clone();
        motion.connect_motion(move |_, _, _| s.input(PenMsg::ResetIdle));
        card.add_controller(motion);

        window.set_child(Some(&card));

        let model = PenMenu {
            open: false,
            battery: None,
            idle_timer: None,
        };
        let widgets = PenWidgets { card, status };
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        w: &mut PenWidgets,
        msg: PenMsg,
        sender: ComponentSender<Self>,
        window: &Self::Root,
    ) {
        match msg {
            PenMsg::Toggle => {
                let next = !self.open;
                self.set_open(next, window, w, &sender);
            }
            PenMsg::GarageChanged(out) => {
                self.set_open(out, window, w, &sender);
            }
            PenMsg::Close => self.set_open(false, window, w, &sender),
            PenMsg::SetBattery(pct) => {
                self.battery = pct;
                self.draw_battery(w);
            }
            PenMsg::ResetIdle => {
                if self.open {
                    self.arm_idle(&sender);
                }
            }
            PenMsg::IdleTimeout => {
                self.idle_timer = None;
                self.set_open(false, window, w, &sender);
            }
            PenMsg::Note => {
                self.set_open(false, window, w, &sender);
                open_note();
            }
            PenMsg::Paint => {
                self.set_open(false, window, w, &sender);
                crate::spawn_detached(&[
                    "systemd-run",
                    "--user",
                    "--scope",
                    "--collect",
                    "--quiet",
                    "--slice=app.slice",
                    "--",
                    "krita",
                ]);
            }
            PenMsg::Snip => {
                self.set_open(false, window, w, &sender);
                markup(true);
            }
            PenMsg::MarkupScreen => {
                self.set_open(false, window, w, &sender);
                markup(false);
            }
        }
    }
}

fn action_row(icon: &str, title: &str, hint: &str) -> gtk::Button {
    let btn = gtk::Button::builder()
        .css_classes(["pen-action"])
        .focusable(false)
        .build();
    let row = gtk::Box::builder()
        .spacing(12)
        .valign(gtk::Align::Center)
        .build();

    let badge = gtk::Box::builder()
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .css_classes(["pen-icon-badge"])
        .build();
    let glyph = gtk::Label::builder()
        .label(icon)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .css_classes(["symbol"])
        .build();
    badge.append(&glyph);
    row.append(&badge);

    let text = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(1)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .build();
    text.append(
        &gtk::Label::builder()
            .label(title)
            .xalign(0.0)
            .css_classes(["pen-action-title"])
            .build(),
    );
    text.append(
        &gtk::Label::builder()
            .label(hint)
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["pen-action-hint"])
            .build(),
    );
    row.append(&text);
    btn.set_child(Some(&row));
    btn
}

/// Creates a blank Excalidraw note in `~/Documents/Notes/_attachments/Excalidraw` and opens it in Obsidian.
pub fn open_note() {
    thread::spawn(|| {
        let vault = glib::home_dir().join("Documents/Notes");
        if !vault.join(".obsidian").is_dir() {
            return;
        }
        let stamp = Local::now().format("%Y-%m-%d %H.%M.%S");
        let rel = format!("_attachments/Excalidraw/Drawing {stamp}.excalidraw.md");
        let full = vault.join(&rel);
        if full.exists() {
            return;
        }
        if let Some(dir) = full.parent()
            && fs::create_dir_all(dir).is_err()
        {
            return;
        }
        if fs::write(&full, blank_excalidraw()).is_err() {
            return;
        }
        // Give Obsidian's vault watcher a moment to index the new file.
        thread::sleep(Duration::from_millis(500));
        let uri = format!("obsidian://open?vault=Notes&file={}", url_encode(&rel));
        let _ = Command::new("systemd-run")
            .args([
                "--user",
                "--scope",
                "--collect",
                "--quiet",
                "--slice=app.slice",
                "--",
                "xdg-open",
                &uri,
            ])
            .spawn();
    });
}

fn blank_excalidraw() -> String {
    let scene = serde_json::json!({
        "type": "excalidraw",
        "version": 2,
        "source": "https://github.com/zsviczian/obsidian-excalidraw-plugin",
        "elements": [],
        "appState": { "gridSize": null, "viewBackgroundColor": "#ffffff" }
    });
    format!(
        "---\n\nexcalidraw-plugin: parsed\ntags: [excalidraw]\n\n---\n\
         ==⚠  Switch to EXCALIDRAW VIEW in the MORE OPTIONS menu of this document. ⚠==\n\n\n\
         ## Drawing\n```json\n{scene}\n```\n%%\n"
    )
}

fn markup(region: bool) {
    thread::spawn(move || {
        let dir = glib::home_dir().join("Pictures/Screenshots");
        let _ = fs::create_dir_all(&dir);
        let out_tmpl = dir
            .join("markup-%Y-%m-%d_%H-%M-%S.png")
            .to_string_lossy()
            .into_owned();

        let png = if region {
            let Ok(sel) = Command::new("slurp").stdin(Stdio::null()).output() else {
                return;
            };
            if !sel.status.success() {
                return;
            }
            let geom = String::from_utf8_lossy(&sel.stdout).trim().to_owned();
            if geom.is_empty() {
                return;
            }
            Command::new("grim").args(["-g", &geom, "-"]).output().ok()
        } else {
            let first = Command::new("grim")
                .args(["-o", crate::tablet::BUILTIN_OUTPUT, "-"])
                .output()
                .ok()
                .filter(|o| o.status.success());
            first.or_else(|| Command::new("grim").arg("-").output().ok())
        };

        let Some(png) = png.filter(|o| o.status.success() && !o.stdout.is_empty()) else {
            return;
        };

        let mut args = vec![
            "--filename",
            "-",
            "--output-filename",
            &out_tmpl,
            "--copy-command",
            "wl-copy",
        ];
        if !region {
            args.push("--fullscreen");
        }
        let Ok(mut satty) = Command::new("satty")
            .args(&args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        else {
            return;
        };
        if let Some(mut stdin) = satty.stdin.take() {
            use std::io::Write;
            let _ = stdin.write_all(&png.stdout);
        }
        let _ = satty.wait();
    });
}

fn url_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn set_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}
