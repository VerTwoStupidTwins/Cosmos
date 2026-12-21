//! The bar's CSS: its stylesheet, the wallpaper's colours, and local overrides, each reloaded when its file
//! changes. The colours go in at a higher priority, so their @define-color names win over the stylesheet's
//! fallbacks.

use std::path::PathBuf;

use relm4::gtk::prelude::*;
use relm4::gtk::{self, gdk, gio, glib};

const BUILT_IN: &str = include_str!("style.css");

pub fn load(on_theme_change: impl Fn() + 'static) {
    let state = glib::user_state_dir().join("theme/cosmos-shell.css");
    let local = glib::user_config_dir().join("cosmos-shell/style.css");
    match std::env::var_os("COSMOS_SHELL_STYLE") {
        Some(path) => watch(
            PathBuf::from(path),
            gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
            None,
        ),
        None => {
            let provider = gtk::CssProvider::new();
            provider.load_from_string(BUILT_IN);
            add(&provider, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION);
        }
    }
    watch(
        state,
        gtk::STYLE_PROVIDER_PRIORITY_USER,
        Some(Box::new(on_theme_change)),
    );
    watch(local, gtk::STYLE_PROVIDER_PRIORITY_USER + 1, None);
}

fn add(provider: &gtk::CssProvider, priority: u32) {
    if let Some(display) = gdk::Display::default() {
        gtk::style_context_add_provider_for_display(&display, provider, priority);
    }
}

/// Loads `path` (nothing if it doesn't exist yet) and again on every change. matugen replaces its files rather
/// than writing them in place, so the directory is watched, not the file.
fn watch(path: PathBuf, priority: u32, on_reload: Option<Box<dyn Fn()>>) {
    let provider = gtk::CssProvider::new();
    provider.connect_parsing_error(|_, section, error| {
        eprintln!("css {}: {error}", section.to_str());
    });
    add(&provider, priority);
    let reload = {
        let provider = provider.clone();
        let path = path.clone();
        move || match std::fs::read_to_string(&path) {
            Ok(css) => provider.load_from_string(&css),
            Err(_) => provider.load_from_string(""),
        }
    };
    reload();

    let Some(dir) = path.parent() else { return };
    let _ = std::fs::create_dir_all(dir);
    match gio::File::for_path(dir)
        .monitor_directory(gio::FileMonitorFlags::WATCH_MOVES, gio::Cancellable::NONE)
    {
        Ok(monitor) => {
            let name = path.file_name().map(|n| n.to_owned());
            monitor.connect_changed(move |_, file, other, event| {
                use gio::FileMonitorEvent as Ev;
                if !matches!(
                    event,
                    Ev::ChangesDoneHint
                        | Ev::Created
                        | Ev::Deleted
                        | Ev::MovedIn
                        | Ev::MovedOut
                        | Ev::Renamed
                ) {
                    return;
                }
                let hit = |f: Option<&gio::File>| {
                    f.and_then(|f| f.basename()).map(|b| b.into_os_string()) == name
                };
                if hit(Some(file)) || hit(other) {
                    reload();
                    if let Some(cb) = &on_reload {
                        cb();
                    }
                }
            });
            // The monitor stops when dropped; it lives as long as the bar.
            std::mem::forget(monitor);
        }
        Err(e) => eprintln!("can't watch {}: {e}", dir.display()),
    }
}
