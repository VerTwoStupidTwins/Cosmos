//! Interval CPU and resident memory for visible processes. Never open cmdline, environ or file descriptors.
use anyhow::{Result, ensure};
use serde::Serialize;
use std::{
    collections::HashMap,
    fs,
    time::{Duration, Instant},
};

struct Stat {
    name: String,
    ticks: u64,
    start: u64,
    rss: u64,
}

fn stat(text: &str) -> Option<Stat> {
    // comm can contain spaces and right parentheses. The last ')' precedes field 3.
    let (_, rest) = text.split_once('(')?;
    let (name, fields) = rest.rsplit_once(')')?;
    let fields: Vec<_> = fields.split_whitespace().collect();
    let number = |i: usize| fields.get(i)?.parse::<u64>().ok();
    Some(Stat {
        name: name.to_string(),
        ticks: number(11)?.checked_add(number(12)?)?,
        start: number(19)?,
        rss: number(21)?,
    })
}

fn snapshot() -> Result<HashMap<u32, Stat>> {
    let mut rows = HashMap::new();
    for entry in fs::read_dir("/proc")?.flatten() {
        let Ok(pid) = entry.file_name().to_string_lossy().parse::<u32>() else {
            continue;
        };
        if pid == std::process::id() {
            continue;
        }
        if let Ok(raw) = fs::read_to_string(entry.path().join("stat"))
            && let Some(row) = stat(&raw)
        {
            rows.insert(pid, row);
        }
    }
    Ok(rows)
}

fn delta(previous: &Stat, now: &Stat) -> Option<u64> {
    if previous.start != now.start || previous.name != now.name {
        return None;
    }
    now.ticks.checked_sub(previous.ticks)
}

fn service(cgroup: &str) -> Option<String> {
    // Only the system slice. Avoid per-user scopes and instance identifiers.
    cgroup.lines().find_map(|line| {
        let path = line.strip_prefix("0::/system.slice/")?;
        let unit = path.split('/').find(|s| s.ends_with(".service"))?;
        (!unit.contains('@') && unit.len() <= 64).then(|| unit.to_owned())
    })
}

#[derive(Serialize, Clone)]
struct Row {
    pid: u32,
    name: String,
    cpu_percent: u64,
    rss_kib: u64,
    service: Option<String>,
}

pub fn sample() -> Result<String> {
    // SAFETY: sysconf with these constant selectors has no pointer arguments.
    let (hz, page) = unsafe {
        (
            libc::sysconf(libc::_SC_CLK_TCK),
            libc::sysconf(libc::_SC_PAGESIZE),
        )
    };
    ensure!(hz > 0 && page >= 1024, "invalid clock or page size");
    let before = snapshot()?;
    let start = Instant::now();
    std::thread::sleep(Duration::from_secs(1));
    let after = snapshot()?;
    let elapsed = start.elapsed();
    let mut rows = Vec::new();
    for (pid, current) in after {
        let Some(ticks) = before.get(&pid).and_then(|old| delta(old, &current)) else {
            continue;
        };
        if current.rss == 0 {
            continue;
        }
        rows.push(Row {
            pid,
            name: current.name,
            cpu_percent: (100.0 * ticks as f64 / hz as f64 / elapsed.as_secs_f64()).round() as u64,
            rss_kib: current.rss * (page as u64 / 1024),
            service: None,
        });
    }
    ensure!(!rows.is_empty(), "no comparable processes");
    let compared = rows.len();
    rows.sort_by_key(|r| std::cmp::Reverse((r.cpu_percent, r.rss_kib)));
    let mut selected: Vec<_> = rows
        .iter()
        .filter(|r| r.cpu_percent > 0)
        .take(8)
        .cloned()
        .collect();
    rows.sort_by_key(|r| std::cmp::Reverse(r.rss_kib));
    // Include media workers even if a hardware encoder leaves little CPU work.
    for row in rows
        .iter()
        .take(6)
        .chain(rows.iter().filter(|r| r.name == "ffmpeg").take(6))
    {
        if !selected.iter().any(|r| r.pid == row.pid) {
            selected.push(row.clone());
        }
    }
    for row in &mut selected {
        let path = format!("/proc/{}", row.pid);
        if let Ok(groups) = fs::read_to_string(format!("{path}/cgroup"))
            && let Ok(raw) = fs::read_to_string(format!("{path}/stat"))
            && let Some(now) = stat(&raw)
            && before
                .get(&row.pid)
                .and_then(|old| delta(old, &now))
                .is_some()
        {
            row.service = service(&groups);
        }
    }
    Ok(serde_json::json!({"interval_ms":elapsed.as_millis(), "compared":compared, "processes":selected}).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cpu_and_resident_fields_ignore_children_and_pid_reuse() {
        let raw = "12 (a ) b) S 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24";
        let row = stat(raw).unwrap();
        assert_eq!(
            (row.name.as_str(), row.ticks, row.start, row.rss),
            ("a ) b", 29, 22, 24)
        );
        assert_eq!(
            delta(&row, &stat(&raw.replace(" 14 ", " 17 ")).unwrap()),
            Some(3)
        );
        assert_eq!(
            delta(&row, &stat(&raw.replace(" 22 ", " 42 ")).unwrap()),
            None
        );
        assert!(stat("12 (exited)").is_none());
    }
    #[test]
    fn only_system_services() {
        assert_eq!(
            service("0::/system.slice/media-av1.service").as_deref(),
            Some("media-av1.service")
        );
        assert!(service("0::/user.slice/session.scope").is_none());
        assert!(service("0::/system.slice/unit@private.service").is_none());
    }
}
