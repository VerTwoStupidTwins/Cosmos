//! Screen recording with `wf-recorder`: a region picked with `slurp` or the whole screen, with desktop audio
//! encoded via VAAPI H.264 to `~/Videos/Recordings`. While picking a region, shows a click-through M3 hint pill
//! above slurp; while recording, reports elapsed seconds for the bar's `REC` pill. Stopping sends SIGINT so
//! wf-recorder finalises the file, then posts a notification with a first-frame thumbnail (click to open).

use std::cell::RefCell;
use std::fs;
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk4_layer_shell::{KeyboardMode, Layer, LayerShell};
use relm4::Sender;
use relm4::gtk::cairo;
use relm4::gtk::prelude::*;
use relm4::gtk::{self, gio, glib};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Region,
    Screen,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum RecState {
    #[default]
    Idle,
    Picking,
    Recording {
        elapsed_secs: u64,
    },
}

pub struct Recorder {
    inner: Rc<RefCell<Inner>>,
}

struct Inner {
    state: RecState,
    child: Option<gio::Subprocess>,
    file: Option<PathBuf>,
    started: Option<Instant>,
    hint: gtk::Window,
    hint_gen: u32,
    emit: Box<dyn Fn(RecState)>,
}

impl Recorder {
    pub fn new<M: Send + 'static>(tx: Sender<M>, wrap: fn(RecState) -> M) -> Self {
        let hint = build_hint_window();
        let inner = Rc::new(RefCell::new(Inner {
            state: RecState::Idle,
            child: None,
            file: None,
            started: None,
            hint,
            hint_gen: 0,
            emit: Box::new(move |s| tx.emit(wrap(s))),
        }));
        Recorder { inner }
    }

    pub fn toggle(&self, mode: Mode) {
        let busy = self.inner.borrow().child.is_some();
        if busy {
            self.stop();
            return;
        }
        match mode {
            Mode::Region => start_region(self.inner.clone()),
            Mode::Screen => start_recording(self.inner.clone(), None, true),
        }
    }

    pub fn stop(&self) {
        let st = self.inner.borrow();
        if let Some(proc) = &st.child {
            // SIGINT lets wf-recorder flush and close the mp4 cleanly; also cancels slurp.
            proc.send_signal(2);
        }
    }
}

impl Drop for Recorder {
    fn drop(&mut self) {
        self.stop();
    }
}

fn set_state(inner: &Rc<RefCell<Inner>>, state: RecState) {
    let mut st = inner.borrow_mut();
    if st.state != state {
        st.state = state;
        (st.emit)(state);
    }
}

fn hide_hint(inner: &Rc<RefCell<Inner>>) {
    let mut st = inner.borrow_mut();
    st.hint_gen = st.hint_gen.wrapping_add(1);
    st.hint.set_visible(false);
}

fn start_region(inner: Rc<RefCell<Inner>>) {
    let args: Vec<&std::ffi::OsStr> = ["slurp", "-b", "#000000aa", "-s", "#00000000", "-w", "2"]
        .into_iter()
        .map(std::ffi::OsStr::new)
        .collect();
    let proc = match gio::Subprocess::newv(&args, gio::SubprocessFlags::STDOUT_PIPE) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("couldn't run slurp: {e}");
            return;
        }
    };

    {
        let mut st = inner.borrow_mut();
        st.child = Some(proc.clone());
        st.hint_gen = st.hint_gen.wrapping_add(1);
        let generation = st.hint_gen;
        let inner_hint = inner.clone();
        // Show slightly after slurp's own overlay so niri stacks the hint above slurp's dimming.
        glib::timeout_add_local_once(Duration::from_millis(350), move || {
            let st = inner_hint.borrow();
            if st.hint_gen == generation && st.state == RecState::Picking {
                st.hint.present();
            }
        });
    }
    set_state(&inner, RecState::Picking);

    glib::spawn_future_local(async move {
        let out = proc.communicate_utf8_future(None).await;
        hide_hint(&inner);
        inner.borrow_mut().child = None;
        let geometry = out
            .ok()
            .filter(|_| proc.is_successful())
            .and_then(|(stdout, _)| stdout)
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        match geometry.map(even_geometry) {
            Some(geom) => start_recording(inner, Some(geom), true),
            None => set_state(&inner, RecState::Idle),
        }
    });
}

/// Rounds `slurp`'s `"X,Y WxH"` width and height down to even pixels (required by NV12 / H.264 encoders).
fn even_geometry(geom: String) -> String {
    let Some((pos, size)) = geom.split_once(' ') else {
        return geom;
    };
    let Some((w, h)) = size.split_once('x') else {
        return geom;
    };
    let (Ok(w), Ok(h)) = (w.parse::<u32>(), h.parse::<u32>()) else {
        return geom;
    };
    let w = (w & !1).max(2);
    let h = (h & !1).max(2);
    format!("{pos} {w}x{h}")
}

fn start_recording(inner: Rc<RefCell<Inner>>, geometry: Option<String>, use_vaapi: bool) {
    let dir = glib::home_dir().join("Videos/Recordings");
    let _ = fs::create_dir_all(&dir);
    let stamp = chrono::Local::now().format("%Y-%m-%d %H-%M-%S");
    let file = dir.join(format!("Recording from {stamp}.mp4"));

    let mut owned = vec!["wf-recorder".to_string()];
    if let Some(geom) = &geometry {
        owned.push("-g".into());
        owned.push(geom.clone());
    }
    if use_vaapi {
        owned.extend([
            "-c".into(),
            "h264_vaapi".into(),
            "-d".into(),
            "/dev/dri/renderD128".into(),
        ]);
    } else {
        owned.extend([
            "-c".into(),
            "libx264".into(),
            "-p".into(),
            "preset=ultrafast".into(),
        ]);
    }
    owned.extend([
        "--audio=@DEFAULT_MONITOR@".into(),
        "-f".into(),
        file.to_string_lossy().into_owned(),
    ]);
    let os_args: Vec<&std::ffi::OsStr> = owned.iter().map(std::ffi::OsStr::new).collect();
    let proc = match gio::Subprocess::newv(&os_args, gio::SubprocessFlags::NONE) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("couldn't run wf-recorder: {e}");
            set_state(&inner, RecState::Idle);
            return;
        }
    };

    let started = Instant::now();
    {
        let mut st = inner.borrow_mut();
        st.child = Some(proc.clone());
        st.file = Some(file.clone());
        st.started = Some(started);
    }
    set_state(&inner, RecState::Recording { elapsed_secs: 0 });

    // Tick elapsed seconds while recording.
    let inner_tick = inner.clone();
    glib::timeout_add_local(Duration::from_secs(1), move || {
        let cur = inner_tick.borrow().started;
        if cur == Some(started) {
            set_state(
                &inner_tick,
                RecState::Recording {
                    elapsed_secs: started.elapsed().as_secs(),
                },
            );
            glib::ControlFlow::Continue
        } else {
            glib::ControlFlow::Break
        }
    });

    // Announce recording once wf-recorder has survived initial encoder setup.
    let inner_announce = inner.clone();
    glib::timeout_add_local_once(Duration::from_millis(400), move || {
        if inner_announce.borrow().started == Some(started) {
            crate::spawn_detached(&[
                "notify-send",
                "--app-name=Recorder",
                "--urgency=low",
                "--expire-time=2500",
                "Recording",
                "Press the key again, or click REC in the bar, to stop.",
            ]);
        }
    });

    glib::spawn_future_local(async move {
        let _ = proc.wait_future().await;
        let failed_fast = !proc.is_successful() && started.elapsed() < Duration::from_secs(2);
        let saved = {
            let mut st = inner.borrow_mut();
            st.child = None;
            st.started = None;
            st.file.take()
        };
        if failed_fast {
            if let Some(path) = &saved {
                let _ = fs::remove_file(path);
            }
            if use_vaapi {
                eprintln!("wf-recorder VA-API failed; retrying with software libx264");
                start_recording(inner, geometry, false);
                return;
            }
            set_state(&inner, RecState::Idle);
            crate::spawn_detached(&[
                "notify-send",
                "--app-name=Recorder",
                "--urgency=critical",
                "Recording failed",
                "Check journalctl --user -u cosmos-shell for wf-recorder errors.",
            ]);
            return;
        }
        set_state(&inner, RecState::Idle);
        if let Some(path) = saved
            && path.exists()
        {
            notify_saved(path);
        }
    });
}

fn notify_saved(path: PathBuf) {
    let thumb_dir = glib::user_cache_dir().join("cosmos-shell/recordings");
    let _ = fs::create_dir_all(&thumb_dir);
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "recording.mp4".into());
    let thumb = thumb_dir.join(format!("{name}.png"));
    let shown = path
        .strip_prefix(glib::home_dir())
        .map(|rel| format!("~/{}", rel.display()))
        .unwrap_or_else(|_| path.display().to_string());

    glib::spawn_future_local(async move {
        let ff_args = [
            "ffmpeg",
            "-loglevel",
            "error",
            "-y",
            "-i",
            &path.to_string_lossy(),
            "-frames:v",
            "1",
            "-vf",
            "scale=640:-2",
            &thumb.to_string_lossy(),
        ];
        let ff_os: Vec<&std::ffi::OsStr> = ff_args.iter().map(std::ffi::OsStr::new).collect();
        if let Ok(ff) = gio::Subprocess::newv(&ff_os, gio::SubprocessFlags::NONE) {
            let _ = ff.wait_future().await;
        }

        let mut args = vec![
            "notify-send".to_string(),
            "--app-name=Recorder".into(),
            "--expire-time=7000".into(),
            "--action=default=Open".into(),
        ];
        if thumb.exists() {
            args.push(format!(
                "--hint=string:image-path:file://{}",
                thumb.display()
            ));
        }
        args.push("Recording saved · click to open".into());
        args.push(shown);

        let notify_os: Vec<&std::ffi::OsStr> = args.iter().map(std::ffi::OsStr::new).collect();
        let Ok(notify) = gio::Subprocess::newv(&notify_os, gio::SubprocessFlags::STDOUT_PIPE)
        else {
            return;
        };
        if let Ok((Some(stdout), _)) = notify.communicate_utf8_future(None).await
            && stdout.trim() == "default"
        {
            crate::spawn_detached(&[
                "systemd-run",
                "--user",
                "--scope",
                "--collect",
                "--quiet",
                "--slice=app.slice",
                "--",
                "xdg-open",
                &path.to_string_lossy(),
            ]);
        }
    });
}

fn build_hint_window() -> gtk::Window {
    let win = gtk::Window::builder()
        .css_classes(["cosmos-rec-hint"])
        .decorated(false)
        .focusable(false)
        .can_target(false)
        .build();
    win.init_layer_shell();
    win.set_namespace(Some("cosmos-rec-hint"));
    win.set_layer(Layer::Overlay);
    win.set_exclusive_zone(-1);
    win.set_keyboard_mode(KeyboardMode::None);

    let box_ = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(4)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .css_classes(["rec-hint-card"])
        .build();
    let title = gtk::Label::builder()
        .label("Drag a region to record")
        .css_classes(["rec-hint-title"])
        .build();
    let sub = gtk::Label::builder()
        .label("Esc cancels")
        .css_classes(["rec-hint-sub"])
        .build();
    box_.append(&title);
    box_.append(&sub);
    win.set_child(Some(&box_));

    // Empty input region so every pointer event passes straight through to slurp.
    win.connect_map(|w| {
        if let Some(surface) = w.surface() {
            surface.set_input_region(Some(&cairo::Region::create()));
        }
    });
    win
}
