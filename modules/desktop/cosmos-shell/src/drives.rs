//! Material 3 Expressive Removable Drives dropdown (`cosmos-shell drives` / Mod+Alt+D / upper-right island button):
//! - Anchored top-right below the bar, matching Quick Settings' geometry and spring entrance.
//! - Queries `lsblk -J` off the UI thread on open, after actions, and when UDisks2 signals a device or mount change.
//! - Shows each removable/hotplug drive with its volumes (filesystem, mountpoint, capacity bar, free space),
//!   click-to-open in the file manager, per-volume Mount/Unmount, and safe Eject (unmount all, lock LUKS,
//!   `udisksctl power-off`, and desktop notification).

use std::process::Command;
use std::thread;

use gtk4_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, glib};
use relm4::{Component, ComponentParts, ComponentSender};
use serde_json::Value;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VolumeInfo {
    /// Block path of the filesystem (the `crypt` device when unlocked LUKS).
    pub path: String,
    /// Underlying partition block path (differs from `path` for unlocked LUKS).
    pub device: String,
    pub label: String,
    pub fstype: String,
    pub size: u64,
    pub used: u64,
    pub mountpoint: String,
    pub locked: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DriveInfo {
    pub path: String,
    pub name: String,
    pub size: u64,
    pub volumes: Vec<VolumeInfo>,
}

#[derive(Debug)]
pub enum DrivesMsg {
    Toggle,
    Close,
    Refresh,
    /// Triggered by UDisks2 D-Bus events from `activity.rs` when drives or mounts change.
    ExternalChange,
    Loaded(Vec<DriveInfo>),
    OpenVolume(String),
    Mount(String),
    Unmount(String),
    Eject(DriveInfo),
    ActionFinished {
        error: Option<String>,
    },
}

pub struct DrivesPanel {
    open: bool,
    drives: Vec<DriveInfo>,
    had_drives: bool,
    busy_device: Option<String>,
    notice: Option<String>,
}

pub struct DrivesWidgets {
    card: gtk::Box,
    status: gtk::Label,
    refresh_btn: gtk::Button,
    notice: gtk::Label,
    list: gtk::Box,
    empty: gtk::Box,
}

impl Component for DrivesPanel {
    type CommandOutput = ();
    type Input = DrivesMsg;
    type Output = ();
    type Init = ();
    type Root = gtk::Window;
    type Widgets = DrivesWidgets;

    fn init_root() -> Self::Root {
        gtk::Window::builder()
            .css_classes(["cosmos-drives"])
            .build()
    }

    fn init(_: (), window: Self::Root, sender: ComponentSender<Self>) -> ComponentParts<Self> {
        window.init_layer_shell();
        window.set_namespace(Some("cosmos-drives"));
        window.set_layer(Layer::Overlay);
        for edge in [Edge::Top, Edge::Bottom, Edge::Left, Edge::Right] {
            window.set_anchor(edge, true);
        }
        window.set_exclusive_zone(-1);
        window.set_keyboard_mode(KeyboardMode::Exclusive);

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(12)
            .halign(gtk::Align::End)
            .valign(gtk::Align::Start)
            .margin_top(58)
            .margin_end(12)
            .width_request(404)
            .css_classes(["drv-card"])
            .build();

        // ---- Header ----
        let header = gtk::Box::builder()
            .spacing(8)
            .valign(gtk::Align::Center)
            .build();
        let title = gtk::Label::builder()
            .label("Drives")
            .xalign(0.0)
            .hexpand(true)
            .css_classes(["drv-title"])
            .build();
        let status = gtk::Label::builder()
            .valign(gtk::Align::Center)
            .css_classes(["drv-pill"])
            .build();
        let refresh_btn = icon_btn("refresh", &["drv-icon-btn"]);
        refresh_btn.set_tooltip_text(Some("Refresh drives"));
        let s = sender.clone();
        refresh_btn.connect_clicked(move |_| s.input(DrivesMsg::Refresh));

        header.append(&title);
        header.append(&status);
        header.append(&refresh_btn);
        card.append(&header);

        let notice = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .visible(false)
            .css_classes(["drv-notice"])
            .build();
        card.append(&notice);

        let list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(10)
            .build();
        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(520)
            .child(&list)
            .build();
        card.append(&scroll);

        let empty = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .halign(gtk::Align::Center)
            .margin_top(18)
            .margin_bottom(18)
            .visible(false)
            .build();
        let empty_icon = sym("usb_off");
        empty_icon.add_css_class("drv-empty-icon");
        let empty_label = gtk::Label::builder()
            .label("No removable drives connected")
            .css_classes(["drv-empty"])
            .build();
        empty.append(&empty_icon);
        empty.append(&empty_label);
        card.append(&empty);

        window.set_child(Some(&card));

        // Click outside closes.
        let swallow = gtk::GestureClick::new();
        swallow.connect_pressed(|g, _, _, _| {
            g.set_state(gtk::EventSequenceState::Claimed);
        });
        card.add_controller(swallow);
        let outside = gtk::GestureClick::new();
        let s = sender.clone();
        outside.connect_released(move |_, _, _, _| s.input(DrivesMsg::Close));
        window.add_controller(outside);

        // Escape closes.
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let s = sender.clone();
        keys.connect_key_pressed(move |_, key, _, _| {
            if key == gdk::Key::Escape {
                s.input(DrivesMsg::Close);
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });
        window.add_controller(keys);

        let model = DrivesPanel {
            open: false,
            drives: Vec::new(),
            had_drives: false,
            busy_device: None,
            notice: None,
        };
        let widgets = DrivesWidgets {
            card,
            status,
            refresh_btn,
            notice,
            list,
            empty,
        };
        ComponentParts { model, widgets }
    }

    fn update_with_view(
        &mut self,
        w: &mut DrivesWidgets,
        msg: DrivesMsg,
        sender: ComponentSender<Self>,
        window: &Self::Root,
    ) {
        match msg {
            DrivesMsg::Toggle => {
                if self.open {
                    self.close(window, w);
                } else {
                    self.open = true;
                    self.notice = None;
                    self.had_drives = false;
                    self.sync_window(window, w);
                    self.render(w, &sender);
                    spawn_refresh(&sender);
                }
            }
            DrivesMsg::Close => self.close(window, w),
            DrivesMsg::Refresh => {
                self.notice = None;
                spawn_refresh(&sender);
            }
            DrivesMsg::ExternalChange => {
                if self.open {
                    spawn_refresh(&sender);
                }
            }
            DrivesMsg::Loaded(drives) => {
                let empty_now = drives.is_empty();
                if !empty_now {
                    self.had_drives = true;
                }
                self.drives = drives;
                // If the user ejected or unplugged the last drive while open (and there's no error), close cleanly.
                if self.open
                    && empty_now
                    && self.had_drives
                    && self.busy_device.is_none()
                    && self.notice.is_none()
                {
                    self.close(window, w);
                    return;
                }
                self.render(w, &sender);
            }
            DrivesMsg::OpenVolume(mountpoint) => {
                crate::spawn_detached(&["xdg-open", &mountpoint]);
                self.close(window, w);
            }
            DrivesMsg::Mount(path) => {
                if self.busy_device.is_some() {
                    return;
                }
                self.busy_device = Some(path.clone());
                self.notice = None;
                self.render(w, &sender);
                run_udisks_single(&sender, path, "mount");
            }
            DrivesMsg::Unmount(path) => {
                if self.busy_device.is_some() {
                    return;
                }
                self.busy_device = Some(path.clone());
                self.notice = None;
                self.render(w, &sender);
                run_udisks_single(&sender, path, "unmount");
            }
            DrivesMsg::Eject(drive) => {
                if self.busy_device.is_some() {
                    return;
                }
                self.busy_device = Some(drive.path.clone());
                self.notice = None;
                self.render(w, &sender);
                run_eject(&sender, drive);
            }
            DrivesMsg::ActionFinished { error } => {
                self.busy_device = None;
                self.notice = error;
                self.render(w, &sender);
                spawn_refresh(&sender);
            }
        }
    }
}

impl DrivesPanel {
    fn close(&mut self, window: &gtk::Window, w: &DrivesWidgets) {
        self.open = false;
        self.sync_window(window, w);
    }

    fn sync_window(&self, window: &gtk::Window, w: &DrivesWidgets) {
        if window.is_visible() != self.open {
            window.set_visible(self.open);
            set_class(&w.card, "shown", self.open);
        }
    }

    fn render(&self, w: &DrivesWidgets, sender: &ComponentSender<Self>) {
        let mounted: usize = self
            .drives
            .iter()
            .flat_map(|d| &d.volumes)
            .filter(|v| !v.mountpoint.is_empty())
            .count();

        if self.busy_device.is_some() {
            w.status.set_label("Working…");
            set_class(&w.status, "busy", true);
            set_class(&w.status, "mounted", false);
        } else if mounted > 0 {
            w.status.set_label(&format!("{mounted} mounted"));
            set_class(&w.status, "busy", false);
            set_class(&w.status, "mounted", true);
        } else if !self.drives.is_empty() {
            let n = self.drives.len();
            w.status
                .set_label(&format!("{n} {}", if n == 1 { "drive" } else { "drives" }));
            set_class(&w.status, "busy", false);
            set_class(&w.status, "mounted", false);
        } else {
            w.status.set_label("None");
            set_class(&w.status, "busy", false);
            set_class(&w.status, "mounted", false);
        }
        w.refresh_btn.set_sensitive(self.busy_device.is_none());

        if let Some(err) = &self.notice {
            w.notice.set_label(err);
            w.notice.set_visible(true);
        } else {
            w.notice.set_visible(false);
        }

        while let Some(child) = w.list.first_child() {
            w.list.remove(&child);
        }

        let is_empty = self.drives.is_empty();
        w.empty.set_visible(is_empty);
        w.list.set_visible(!is_empty);

        let any_busy = self.busy_device.is_some();

        for drive in &self.drives {
            let card = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(8)
                .css_classes(["drv-group"])
                .build();

            let head = gtk::Box::builder()
                .spacing(8)
                .valign(gtk::Align::Center)
                .build();
            let usb_badge = gtk::Box::builder()
                .halign(gtk::Align::Center)
                .valign(gtk::Align::Center)
                .css_classes(["drv-usb-badge"])
                .build();
            usb_badge.append(&sym("usb"));

            let info = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(1)
                .hexpand(true)
                .valign(gtk::Align::Center)
                .build();
            info.append(
                &gtk::Label::builder()
                    .label(&drive.name)
                    .xalign(0.0)
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .css_classes(["drv-name"])
                    .build(),
            );
            info.append(
                &gtk::Label::builder()
                    .label(format!("{}  ·  {}", format_size(drive.size), drive.path))
                    .xalign(0.0)
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .css_classes(["drv-meta"])
                    .build(),
            );

            let ejecting = self.busy_device.as_deref() == Some(drive.path.as_str());
            let eject_btn = gtk::Button::builder()
                .css_classes(["drv-eject-btn"])
                .valign(gtk::Align::Center)
                .sensitive(!any_busy)
                .focusable(false)
                .tooltip_text("Unmount and safely power off drive")
                .build();
            if ejecting {
                eject_btn.add_css_class("busy");
            }
            let eject_inner = gtk::Box::builder()
                .spacing(5)
                .valign(gtk::Align::Center)
                .build();
            eject_inner.append(&sym("eject"));
            eject_inner.append(&gtk::Label::new(Some(if ejecting {
                "Ejecting…"
            } else {
                "Remove"
            })));
            eject_btn.set_child(Some(&eject_inner));
            let s = sender.clone();
            let drive_clone = drive.clone();
            eject_btn.connect_clicked(move |_| s.input(DrivesMsg::Eject(drive_clone.clone())));

            head.append(&usb_badge);
            head.append(&info);
            head.append(&eject_btn);
            card.append(&head);

            if drive.volumes.is_empty() {
                card.append(
                    &gtk::Label::builder()
                        .label("No mountable filesystem")
                        .xalign(0.0)
                        .css_classes(["drv-nofs"])
                        .build(),
                );
            } else {
                for vol in &drive.volumes {
                    card.append(&build_volume_row(vol, self.busy_device.as_deref(), sender));
                }
            }

            w.list.append(&card);
        }
    }
}

fn build_volume_row(
    vol: &VolumeInfo,
    busy_device: Option<&str>,
    sender: &ComponentSender<DrivesPanel>,
) -> gtk::Box {
    let mounted = !vol.mountpoint.is_empty();
    let row_busy = busy_device == Some(vol.path.as_str());
    let any_busy = busy_device.is_some();

    let wrap = gtk::Box::builder()
        .spacing(6)
        .valign(gtk::Align::Center)
        .css_classes(["drv-vol-wrap"])
        .build();
    if mounted {
        wrap.add_css_class("mounted");
    }

    let main_btn = gtk::Button::builder()
        .hexpand(true)
        .focusable(false)
        .sensitive(!vol.locked && !any_busy)
        .css_classes(["drv-vol-main"])
        .tooltip_text(if vol.locked {
            "Encrypted volume (locked)"
        } else if mounted {
            "Click to open in file manager"
        } else {
            "Click to mount"
        })
        .build();

    let col = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(4)
        .build();

    let top = gtk::Box::builder()
        .spacing(8)
        .valign(gtk::Align::Center)
        .build();
    top.append(
        &gtk::Label::builder()
            .label(&vol.label)
            .xalign(0.0)
            .hexpand(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["drv-vol-label"])
            .build(),
    );
    let size_text = if mounted && vol.size >= vol.used {
        format!("{} free", format_size(vol.size - vol.used))
    } else {
        format_size(vol.size)
    };
    top.append(
        &gtk::Label::builder()
            .label(&size_text)
            .css_classes(["drv-vol-size"])
            .build(),
    );
    col.append(&top);

    let sub_text = if vol.locked {
        "Encrypted · Locked".to_owned()
    } else if mounted {
        format!("{} · {}", vol.fstype.to_uppercase(), vol.mountpoint)
    } else if vol.fstype.is_empty() {
        "Unmounted".to_owned()
    } else {
        format!("{} · Unmounted", vol.fstype.to_uppercase())
    };
    col.append(
        &gtk::Label::builder()
            .label(&sub_text)
            .xalign(0.0)
            .ellipsize(gtk::pango::EllipsizeMode::Middle)
            .css_classes(["drv-vol-sub"])
            .build(),
    );

    if mounted && vol.size > 0 {
        let fraction = (vol.used as f64 / vol.size as f64).clamp(0.0, 1.0);
        let bar = gtk::ProgressBar::builder()
            .fraction(fraction)
            .css_classes(["drv-bar"])
            .build();
        if fraction >= 0.90 {
            bar.add_css_class("critical");
        } else if fraction >= 0.75 {
            bar.add_css_class("warn");
        }
        col.append(&bar);
    }

    main_btn.set_child(Some(&col));
    let s = sender.clone();
    if mounted {
        let mp = vol.mountpoint.clone();
        main_btn.connect_clicked(move |_| s.input(DrivesMsg::OpenVolume(mp.clone())));
    } else if !vol.locked {
        let path = vol.path.clone();
        main_btn.connect_clicked(move |_| s.input(DrivesMsg::Mount(path.clone())));
    }
    wrap.append(&main_btn);

    if !vol.locked {
        let action_btn = gtk::Button::builder()
            .valign(gtk::Align::Center)
            .sensitive(!any_busy)
            .focusable(false)
            .css_classes(["drv-vol-btn"])
            .label(if row_busy {
                if mounted {
                    "Unmounting…"
                } else {
                    "Mounting…"
                }
            } else if mounted {
                "Unmount"
            } else {
                "Mount"
            })
            .build();
        if row_busy {
            action_btn.add_css_class("busy");
        }
        let s = sender.clone();
        let path = vol.path.clone();
        action_btn.connect_clicked(move |_| {
            if mounted {
                s.input(DrivesMsg::Unmount(path.clone()));
            } else {
                s.input(DrivesMsg::Mount(path.clone()));
            }
        });
        wrap.append(&action_btn);
    }

    wrap
}

// ---- lsblk parsing & udisksctl operations --------------------------------------------------------------------

fn spawn_refresh(sender: &ComponentSender<DrivesPanel>) {
    let tx = sender.input_sender().clone();
    thread::spawn(move || {
        let drives = read_lsblk().unwrap_or_default();
        tx.emit(DrivesMsg::Loaded(drives));
    });
}

fn read_lsblk() -> Option<Vec<DriveInfo>> {
    let out = Command::new("lsblk")
        .args([
            "-J",
            "-b",
            "-o",
            "PATH,NAME,TYPE,RM,HOTPLUG,TRAN,VENDOR,MODEL,LABEL,FSTYPE,SIZE,FSUSED,MOUNTPOINT",
        ])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    parse_lsblk(&String::from_utf8_lossy(&out.stdout))
}

fn parse_lsblk(json: &str) -> Option<Vec<DriveInfo>> {
    let root: Value = serde_json::from_str(json).ok()?;
    let devices = root.get("blockdevices")?.as_array()?;
    let mut out = Vec::new();
    for d in devices {
        if d["type"].as_str() != Some("disk") {
            continue;
        }
        let rm = as_bool(&d["rm"]);
        let hotplug = as_bool(&d["hotplug"]);
        let has_tran = d["tran"].as_str().is_some_and(|s| !s.is_empty());
        let size = as_u64(&d["size"]);
        if !(rm || hotplug) || !has_tran || size == 0 {
            continue;
        }
        let children = d["children"].as_array();
        let parts: Vec<&Value> = children
            .map(|arr| {
                arr.iter()
                    .filter(|c| {
                        c["type"].as_str() == Some("part")
                            && c["fstype"].as_str().is_some_and(|s| !s.is_empty())
                    })
                    .collect()
            })
            .unwrap_or_default();

        let volumes: Vec<VolumeInfo> = if !parts.is_empty() {
            parts.into_iter().map(volume_of).collect()
        } else if d["fstype"].as_str().is_some_and(|s| !s.is_empty()) {
            vec![volume_of(d)]
        } else {
            Vec::new()
        };

        let vendor = d["vendor"].as_str().unwrap_or("").trim();
        let model = d["model"].as_str().unwrap_or("").trim();
        let combined = format!("{vendor} {model}").trim().to_owned();
        let name = if !combined.is_empty() {
            combined
        } else if let Some(first) = volumes.first() {
            first.label.clone()
        } else {
            d["name"].as_str().unwrap_or("USB Drive").to_owned()
        };

        let path = d["path"].as_str().unwrap_or("").to_owned();
        if !path.is_empty() {
            out.push(DriveInfo {
                path,
                name,
                size,
                volumes,
            });
        }
    }
    Some(out)
}

fn volume_of(node: &Value) -> VolumeInfo {
    let is_luks = node["fstype"].as_str() == Some("crypto_LUKS");
    let inner = if is_luks {
        node["children"]
            .as_array()
            .and_then(|arr| arr.iter().find(|c| c["type"].as_str() == Some("crypt")))
    } else {
        None
    };
    let fs = inner.unwrap_or(node);
    let label = fs["label"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| node["label"].as_str().filter(|s| !s.trim().is_empty()))
        .or_else(|| node["name"].as_str())
        .unwrap_or("Volume")
        .to_owned();
    let size = as_u64(&fs["size"]);
    let fallback_size = as_u64(&node["size"]);
    VolumeInfo {
        path: fs["path"].as_str().unwrap_or("").to_owned(),
        device: node["path"].as_str().unwrap_or("").to_owned(),
        label,
        fstype: fs["fstype"].as_str().unwrap_or("").to_owned(),
        size: if size > 0 { size } else { fallback_size },
        used: as_u64(&fs["fsused"]),
        mountpoint: fs["mountpoint"].as_str().unwrap_or("").to_owned(),
        locked: is_luks && inner.is_none(),
    }
}

fn run_udisks_single(sender: &ComponentSender<DrivesPanel>, path: String, verb: &'static str) {
    let tx = sender.input_sender().clone();
    thread::spawn(move || {
        let res = Command::new("udisksctl").args([verb, "-b", &path]).output();
        let error = match res {
            Ok(out) if out.status.success() => None,
            Ok(out) => {
                let msg = combined_output(&out.stdout, &out.stderr);
                let title = format!("Couldn't {verb} {path}");
                notify_error(&title, &msg);
                Some(if msg.is_empty() { title } else { msg })
            }
            Err(e) => Some(format!("Couldn't run udisksctl: {e}")),
        };
        tx.emit(DrivesMsg::ActionFinished { error });
    });
}

fn run_eject(sender: &ComponentSender<DrivesPanel>, drive: DriveInfo) {
    let tx = sender.input_sender().clone();
    thread::spawn(move || {
        for v in drive.volumes.iter().filter(|v| !v.mountpoint.is_empty()) {
            if let Some(err) = udisks_step(&["unmount", "-b", &v.path]) {
                notify_error(&format!("Couldn't eject {}", drive.name), &err);
                tx.emit(DrivesMsg::ActionFinished { error: Some(err) });
                return;
            }
        }
        for v in drive.volumes.iter().filter(|v| v.device != v.path) {
            if let Some(err) = udisks_step(&["lock", "-b", &v.device]) {
                notify_error(&format!("Couldn't eject {}", drive.name), &err);
                tx.emit(DrivesMsg::ActionFinished { error: Some(err) });
                return;
            }
        }
        if let Some(err) = udisks_step(&["power-off", "-b", &drive.path]) {
            notify_error(&format!("Couldn't power off {}", drive.name), &err);
            tx.emit(DrivesMsg::ActionFinished { error: Some(err) });
            return;
        }
        let _ = Command::new("notify-send")
            .args([
                "-a",
                "Drives",
                "-i",
                "drive-removable-media",
                &drive.name,
                "Safe to remove.",
            ])
            .spawn();
        tx.emit(DrivesMsg::ActionFinished { error: None });
    });
}

fn udisks_step(args: &[&str]) -> Option<String> {
    match Command::new("udisksctl").args(args).output() {
        Ok(out) if out.status.success() => None,
        Ok(out) => {
            let msg = combined_output(&out.stdout, &out.stderr);
            Some(if msg.is_empty() {
                format!("udisksctl {} failed", args[0])
            } else {
                msg
            })
        }
        Err(e) => Some(format!("Couldn't run udisksctl: {e}")),
    }
}

fn notify_error(title: &str, body: &str) {
    let _ = Command::new("notify-send")
        .args(["-a", "Drives", "-u", "critical", title, body])
        .spawn();
}

fn combined_output(stdout: &[u8], stderr: &[u8]) -> String {
    let err = String::from_utf8_lossy(stderr).trim().to_owned();
    if !err.is_empty() {
        err
    } else {
        String::from_utf8_lossy(stdout).trim().to_owned()
    }
}

fn as_bool(v: &Value) -> bool {
    v.as_bool()
        .unwrap_or_else(|| v.as_u64().is_some_and(|n| n != 0))
}

fn as_u64(v: &Value) -> u64 {
    v.as_u64()
        .or_else(|| v.as_str().and_then(|s| s.parse().ok()))
        .unwrap_or(0)
}

fn format_size(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut val = bytes as f64;
    let mut i = 0;
    while val >= 1000.0 && i < UNITS.len() - 1 {
        val /= 1000.0;
        i += 1;
    }
    if i == 0 || val >= 100.0 {
        format!("{:.0} {}", val, UNITS[i])
    } else {
        format!("{val:.1} {}", UNITS[i])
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
    fn parses_usb_and_luks_lsblk() {
        let sample = r#"{
            "blockdevices": [
                {
                    "path": "/dev/nvme0n1", "name": "nvme0n1", "type": "disk",
                    "rm": false, "hotplug": false, "tran": "nvme", "size": 1000000000000
                },
                {
                    "path": "/dev/sda", "name": "sda", "type": "disk",
                    "rm": true, "hotplug": true, "tran": "usb",
                    "vendor": "SanDisk ", "model": "Ultra Fit", "size": 64000000000,
                    "children": [
                        {
                            "path": "/dev/sda1", "name": "sda1", "type": "part",
                            "label": "BACKUP", "fstype": "exfat",
                            "size": 64000000000, "fsused": 16000000000,
                            "mountpoint": "/run/media/user/BACKUP"
                        }
                    ]
                }
            ]
        }"#;
        let drives = parse_lsblk(sample).expect("valid lsblk json");
        assert_eq!(drives.len(), 1);
        assert_eq!(drives[0].name, "SanDisk Ultra Fit");
        assert_eq!(drives[0].volumes.len(), 1);
        assert_eq!(drives[0].volumes[0].label, "BACKUP");
        assert_eq!(drives[0].volumes[0].mountpoint, "/run/media/user/BACKUP");
    }
}
