//! Screenshot notifications: whenever niri announces a saved screenshot on its event stream, post a 7-second
//! notification with a thumbnail and path; clicking it opens the image in `satty` to annotate and save beside it
//! as `<stem>-annotated.png`.

use std::path::Path;
use std::process::Command;
use std::thread;

use relm4::gtk::glib;

pub fn announce(path: String) {
    thread::spawn(move || {
        let shown = pretty_path(&path);
        let hint_img = format!("string:image-path:file://{path}");
        let Ok(out) = Command::new("notify-send")
            .args([
                "--app-name=Screenshot",
                "--expire-time=7000",
                "--hint",
                &hint_img,
                "--hint=boolean:x-cosmos-preview:true",
                "--action=default=Annotate",
                "Screenshot saved · click to annotate",
                &shown,
            ])
            .output()
        else {
            return;
        };
        if String::from_utf8_lossy(&out.stdout).trim() == "default" {
            annotate(&path);
        }
    });
}

fn annotate(path: &str) {
    let out = annotated_path(path);
    let _ = Command::new("systemd-run")
        .args([
            "--user",
            "--scope",
            "--collect",
            "--quiet",
            "--slice=app.slice",
            "--",
            "satty",
            "--filename",
            path,
            "--output-filename",
            &out,
            "--copy-command",
            "wl-copy",
        ])
        .spawn();
}

fn pretty_path(path: &str) -> String {
    let home = glib::home_dir();
    if let Ok(rel) = Path::new(path).strip_prefix(&home) {
        return format!("~/{}", rel.display());
    }
    path.to_owned()
}

fn annotated_path(path: &str) -> String {
    let p = Path::new(path);
    let parent = p.parent().unwrap_or_else(|| Path::new(""));
    let stem = p
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("screenshot");
    let filename = format!("{stem}-annotated.png");
    if parent.as_os_str().is_empty() {
        filename
    } else {
        parent.join(filename).to_string_lossy().into_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn annotated_path_replaces_ext() {
        assert_eq!(
            annotated_path("/home/u/Pictures/Screenshots/shot.png"),
            "/home/u/Pictures/Screenshots/shot-annotated.png"
        );
        assert_eq!(annotated_path("shot"), "shot-annotated.png");
    }
}
