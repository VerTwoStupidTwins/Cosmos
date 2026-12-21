//! Keyboard backlight manager for hosts with a `*::kbd_backlight` LED:
//! - Remembers the owner's brightness level (0–100%) in `$XDG_STATE_HOME/cosmos-shell/kbdlight`
//!   (importing any existing `$XDG_STATE_HOME/quickshell/kbdlight` level on first run).
//! - Adjusts in 10% steps on `cosmos-shell kbdlight up|down` and shows a `swayosd-client` OSD bar.
//! - Blanks the LED while idle (driven by `hypridle`'s 60s listener via `idle-on`/`idle-off`, which
//!   respects Caffeine inhibitors) or while folded into tablet mode, restoring the remembered level on resume.
//! - Completely inert on machines without a keyboard backlight LED.

use std::fs;
use std::path::PathBuf;
use std::process::Command;
use std::thread;

use relm4::Sender;
use relm4::gtk::glib;

const DEVICE: &str = "*::kbd_backlight";
const STEP: i32 = 10;

#[derive(Debug, Clone, Copy)]
pub enum KbdLightAction {
    Up,
    Down,
    IdleOn,
    IdleOff,
}

#[derive(Default)]
pub struct KbdLight {
    available: bool,
    level: u8,
    idle: bool,
    tablet: bool,
}

impl KbdLight {
    /// Probes for a `*::kbd_backlight` LED off the UI thread and calls `wrap(level)` if present.
    pub fn probe<M: Send + 'static>(tx: Sender<M>, wrap: fn(u8) -> M) {
        thread::spawn(move || {
            let Ok(out) = Command::new("brightnessctl")
                .args(["--machine-readable", "--device", DEVICE])
                .output()
            else {
                return;
            };
            if !out.status.success() {
                return;
            }
            let text = String::from_utf8_lossy(&out.stdout);
            let fields: Vec<&str> = text.trim().split(',').collect();
            if fields.len() < 4 || fields[1] != "leds" {
                return;
            }
            let hw_level = fields[3]
                .trim_end_matches('%')
                .parse::<u8>()
                .unwrap_or(50)
                .min(100);
            let level = load_saved_level().unwrap_or(hw_level);
            tx.emit(wrap(level));
        });
    }

    pub fn set_available(&mut self, level: u8) {
        self.available = true;
        self.level = level.min(100);
        self.apply();
    }

    pub fn handle(&mut self, action: KbdLightAction) {
        if !self.available {
            return;
        }
        match action {
            KbdLightAction::Up => self.adjust(STEP),
            KbdLightAction::Down => self.adjust(-STEP),
            KbdLightAction::IdleOn => {
                if !self.idle {
                    self.idle = true;
                    self.apply();
                }
            }
            KbdLightAction::IdleOff => {
                if self.idle {
                    self.idle = false;
                    self.apply();
                }
            }
        }
    }

    pub fn set_tablet(&mut self, tablet: bool) {
        if self.tablet != tablet {
            self.tablet = tablet;
            if self.available {
                self.apply();
            }
        }
    }

    fn adjust(&mut self, delta: i32) {
        self.idle = false;
        self.level = (self.level as i32 + delta).clamp(0, 100) as u8;
        save_level(self.level);
        self.apply();
        let progress = format!("{:.2}", self.level as f64 / 100.0);
        crate::spawn_detached(&[
            "swayosd-client",
            "--custom-icon",
            "keyboard-brightness-symbolic",
            "--custom-progress",
            &progress,
        ]);
    }

    fn apply(&self) {
        let target = if self.idle || self.tablet {
            0
        } else {
            self.level
        };
        let pct = format!("{target}%");
        crate::spawn_detached(&["brightnessctl", "--quiet", "--device", DEVICE, "set", &pct]);
    }
}

fn state_path() -> PathBuf {
    glib::user_state_dir().join("cosmos-shell/kbdlight")
}

fn load_saved_level() -> Option<u8> {
    for path in [
        state_path(),
        glib::user_state_dir().join("quickshell/kbdlight"),
    ] {
        if let Ok(text) = fs::read_to_string(&path)
            && let Ok(n) = text.trim().parse::<u8>()
        {
            return Some(n.min(100));
        }
    }
    None
}

fn save_level(level: u8) {
    let path = state_path();
    if let Some(dir) = path.parent() {
        let _ = fs::create_dir_all(dir);
    }
    let _ = fs::write(path, level.to_string());
}
