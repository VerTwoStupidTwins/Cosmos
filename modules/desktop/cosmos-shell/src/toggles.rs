//! Session toggles owned by cosmos-shell:
//! - Caffeine: holds an `org.freedesktop.ScreenSaver` idle inhibitor on niri, blocking hypridle and kbdlight idle.
//! - Night light: runs `gammastep -m wayland -O 4500` and remembers on/off across restarts and logins.

use std::cell::RefCell;
use std::fs;
use std::path::PathBuf;
use std::rc::Rc;

use relm4::gtk::prelude::*;
use relm4::gtk::{gio, glib};

const NIGHT_TEMP: &str = "4500";

/// Holds a niri ScreenSaver idle-inhibitor cookie while active.
#[derive(Clone, Default)]
pub struct Caffeine {
    inner: Rc<RefCell<CaffeineState>>,
}

#[derive(Default)]
struct CaffeineState {
    active: bool,
    cookie: Option<u32>,
}

impl Caffeine {
    pub fn is_active(&self) -> bool {
        self.inner.borrow().active
    }

    pub fn toggle(&self) -> bool {
        let mut st = self.inner.borrow_mut();
        st.active = !st.active;
        let now = st.active;
        if now {
            let inner = self.inner.clone();
            glib::spawn_future_local(async move {
                match inhibit_screensaver().await {
                    Ok(cookie) => {
                        let keep = {
                            let mut st = inner.borrow_mut();
                            if st.active {
                                st.cookie = Some(cookie);
                                true
                            } else {
                                false
                            }
                        };
                        if !keep {
                            // Toggled back off before the D-Bus reply returned.
                            uninhibit_screensaver(cookie).await;
                        }
                    }
                    Err(e) => eprintln!("caffeine inhibit failed: {e}"),
                }
            });
        } else if let Some(cookie) = st.cookie.take() {
            glib::spawn_future_local(async move {
                uninhibit_screensaver(cookie).await;
            });
        }
        now
    }
}

async fn inhibit_screensaver() -> Result<u32, glib::Error> {
    let bus = gio::bus_get_future(gio::BusType::Session).await?;
    let reply = bus
        .call_future(
            Some("org.freedesktop.ScreenSaver"),
            "/org/freedesktop/ScreenSaver",
            "org.freedesktop.ScreenSaver",
            "Inhibit",
            Some(&("cosmos-shell", "Caffeine").to_variant()),
            Some(glib::VariantTy::new("(u)").unwrap()),
            gio::DBusCallFlags::NONE,
            2000,
        )
        .await?;
    Ok(reply.child_value(0).get::<u32>().unwrap_or_default())
}

async fn uninhibit_screensaver(cookie: u32) {
    let Ok(bus) = gio::bus_get_future(gio::BusType::Session).await else {
        return;
    };
    let _ = bus
        .call_future(
            Some("org.freedesktop.ScreenSaver"),
            "/org/freedesktop/ScreenSaver",
            "org.freedesktop.ScreenSaver",
            "UnInhibit",
            Some(&(cookie,).to_variant()),
            None,
            gio::DBusCallFlags::NONE,
            2000,
        )
        .await;
}

/// Manages `gammastep` and remembers its state in `$XDG_STATE_HOME/cosmos-shell/nightlight`.
pub struct NightLight {
    active: bool,
    child: Option<gio::Subprocess>,
    state_path: PathBuf,
}

impl NightLight {
    pub fn restore() -> Self {
        let state_path = glib::user_state_dir().join("cosmos-shell/nightlight");
        let saved = fs::read_to_string(&state_path)
            .or_else(|_| fs::read_to_string(glib::user_state_dir().join("quickshell/nightlight")))
            .unwrap_or_default();
        let mut nl = NightLight {
            active: false,
            child: None,
            state_path,
        };
        if saved.trim() == "on" {
            nl.set(true, false);
        }
        nl
    }

    pub fn is_active(&self) -> bool {
        self.active
    }

    pub fn toggle(&mut self) -> bool {
        self.set(!self.active, true);
        self.active
    }

    fn set(&mut self, on: bool, persist: bool) {
        if self.active == on {
            return;
        }
        self.active = on;
        if on {
            let args: Vec<&std::ffi::OsStr> = ["gammastep", "-m", "wayland", "-O", NIGHT_TEMP]
                .into_iter()
                .map(std::ffi::OsStr::new)
                .collect();
            match gio::Subprocess::newv(&args, gio::SubprocessFlags::NONE) {
                Ok(proc) => {
                    proc.wait_async(gio::Cancellable::NONE, |_| {});
                    self.child = Some(proc);
                }
                Err(e) => {
                    eprintln!("couldn't run gammastep: {e}");
                    self.active = false;
                }
            }
        } else if let Some(proc) = self.child.take() {
            // SIGTERM lets gammastep restore normal gamma cleanly before exiting.
            proc.send_signal(15);
        }

        if persist {
            if let Some(parent) = self.state_path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            let _ = fs::write(&self.state_path, if self.active { "on\n" } else { "off\n" });
        }
    }
}

impl Drop for NightLight {
    fn drop(&mut self) {
        if let Some(proc) = self.child.take() {
            proc.send_signal(15);
        }
    }
}
