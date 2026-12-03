//! swaync's state through `swaync-client --subscribe`, which prints a JSON line per change:
//! {"count": 3, "dnd": false, "visible": false, "inhibited": false}. Restarted when it ends (swaync restarting).

use std::io::{BufRead, BufReader};
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

use relm4::Sender;

const CLIENT: &str = "swaync-client";

pub fn follow<M: Send + 'static>(tx: Sender<M>, wrap: fn(u32, bool) -> M) {
    thread::spawn(move || {
        loop {
            match Command::new(CLIENT)
                .arg("--subscribe")
                .stdout(Stdio::piped())
                .spawn()
            {
                Ok(mut child) => {
                    if let Some(out) = child.stdout.take() {
                        for line in BufReader::new(out).lines().map_while(Result::ok) {
                            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&line) {
                                let count = v["count"].as_u64().unwrap_or(0) as u32;
                                let dnd = v["dnd"].as_bool().unwrap_or(false);
                                tx.emit(wrap(count, dnd));
                            }
                        }
                    }
                    let _ = child.wait();
                }
                Err(e) => eprintln!("couldn't run {CLIENT}: {e}"),
            }
            thread::sleep(Duration::from_secs(2));
        }
    });
}

fn run(args: &[&str]) {
    if let Err(e) = Command::new(CLIENT)
        .args(args)
        .spawn()
        .and_then(|mut c| c.wait())
    {
        eprintln!("couldn't run {CLIENT}: {e}");
    }
}

pub fn toggle_panel() {
    run(&["--toggle-panel", "--skip-wait"]);
}

pub fn toggle_dnd() {
    run(&["--toggle-dnd", "--skip-wait"]);
}
