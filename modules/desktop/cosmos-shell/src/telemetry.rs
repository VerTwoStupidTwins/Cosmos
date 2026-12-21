//! Native Rust system telemetry and homelab report parser for the unified Dashboard:
//! - Reads `/proc` and `/sys` directly in-process every 2 seconds (no bash forks), maintaining a 3-minute
//!   (90-sample) ring buffer for CPU, memory, GPU, and network sparklines at negligible CPU cost.
//! - Refreshes IPv4 addresses (`ip -4 -br addr`) and disk usage (`df`) only when requested (while open).
//! - Parses per-host JSON lines emitted by `COSMOS_LAB_CMD` (`monitor.labCommand` in `monitor.nix`).

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::fs;
use std::path::Path;
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use relm4::Sender;
use serde_json::Value;

pub const HISTORY_CAP: usize = 90;

#[derive(Debug, Clone, Default)]
pub struct HostStaticInfo {
    pub hostname: String,
    pub kernel: String,
    pub nixos: String,
    pub revision: String,
}

#[derive(Debug, Clone, Default)]
pub struct GpuStats {
    pub busy: f64,
    pub vram_used: u64,
    pub vram_total: u64,
    pub temp_c: Option<f64>,
}

#[derive(Debug, Clone, Default)]
pub struct BatteryStats {
    pub percent: u8,
    pub status: String,
    pub watts: f64,
    pub hours_left: Option<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiskStats {
    pub mount: String,
    pub size: u64,
    pub used: u64,
}

#[derive(Debug, Clone, Default)]
pub struct SystemSnapshot {
    pub info: HostStaticInfo,
    pub uptime_secs: f64,
    pub cpu: f64,
    pub cores: Vec<f64>,
    pub cpu_temp_c: Option<f64>,
    pub freq_ghz: f64,
    pub load: String,
    pub cpu_history: Vec<f64>,

    pub mem_total: u64,
    pub mem_used: u64,
    pub swap_total: u64,
    pub swap_used: u64,
    pub mem_history: Vec<f64>,

    pub gpu: Option<GpuStats>,
    pub gpu_history: Vec<f64>,

    pub battery: Option<BatteryStats>,

    pub net_device: String,
    pub rx_rate: f64,
    pub tx_rate: f64,
    pub rx_history: Vec<f64>,
    pub tx_history: Vec<f64>,
    pub addresses: Vec<(String, String)>,

    pub disks: Vec<DiskStats>,
    pub nvme_temp_c: Option<f64>,
}

/// Starts the 2-second in-process `/proc` + `/sys` sampler on a background thread.
/// `active_flag` is set while the System tab is visible so `ip`/`df` only run when needed.
pub fn follow_system<M: Send + 'static>(
    active_flag: Arc<AtomicBool>,
    tx: Sender<M>,
    wrap: fn(SystemSnapshot) -> M,
) {
    thread::spawn(move || {
        let info = read_static_info();
        let mut prev_cpu: HashMap<String, (u64, u64)> = HashMap::new();
        let mut prev_net: Option<(String, Instant, u64, u64)> = None;
        let mut cpu_hist: VecDeque<f64> = VecDeque::with_capacity(HISTORY_CAP);
        let mut mem_hist: VecDeque<f64> = VecDeque::with_capacity(HISTORY_CAP);
        let mut gpu_hist: VecDeque<f64> = VecDeque::with_capacity(HISTORY_CAP);
        let mut rx_hist: VecDeque<f64> = VecDeque::with_capacity(HISTORY_CAP);
        let mut tx_hist: VecDeque<f64> = VecDeque::with_capacity(HISTORY_CAP);
        let mut last_slow = Instant::now() - Duration::from_secs(60);
        let mut addresses: Vec<(String, String)> = Vec::new();
        let mut disks: Vec<DiskStats> = Vec::new();

        loop {
            let mut snap = SystemSnapshot {
                info: info.clone(),
                ..Default::default()
            };

            // CPU usage & per-core breakdown.
            let (total_cpu, cores) = sample_cpu(&mut prev_cpu);
            if let Some(c) = total_cpu {
                snap.cpu = c;
                push_hist(&mut cpu_hist, c);
            }
            snap.cores = cores;
            snap.cpu_history = cpu_hist.iter().copied().collect();

            snap.freq_ghz = read_avg_freq_ghz();
            snap.load = read_loadavg();
            snap.uptime_secs = read_uptime();

            // Memory & swap.
            let (mt, mu, st, su) = read_meminfo();
            snap.mem_total = mt;
            snap.mem_used = mu;
            snap.swap_total = st;
            snap.swap_used = su;
            if mt > 0 {
                push_hist(&mut mem_hist, mu as f64 / mt as f64);
            }
            snap.mem_history = mem_hist.iter().copied().collect();

            // Temperatures (hwmon).
            let temps = read_hwmon_temps();
            snap.cpu_temp_c = temps.cpu;
            snap.nvme_temp_c = temps.nvme;

            // GPU (DRM sysfs, e.g. amdgpu).
            if let Some(mut gpu) = read_gpu_sysfs() {
                gpu.temp_c = temps.gpu;
                push_hist(&mut gpu_hist, gpu.busy);
                snap.gpu = Some(gpu);
            }
            snap.gpu_history = gpu_hist.iter().copied().collect();

            // Battery (laptops).
            snap.battery = read_battery();

            // Default route & network rates from /proc/net/route + /proc/net/dev.
            let net_dev = read_default_route_dev().unwrap_or_default();
            snap.net_device = net_dev.clone();
            if !net_dev.is_empty()
                && let Some((rx, tx_bytes)) = read_net_dev_bytes(&net_dev)
            {
                let now = Instant::now();
                if let Some((ref prev_dev, prev_t, prev_rx, prev_tx)) = prev_net
                    && prev_dev == &net_dev
                {
                    let dt = now.duration_since(prev_t).as_secs_f64();
                    if dt > 0.0 {
                        let rx_r = rx.saturating_sub(prev_rx) as f64 / dt;
                        let tx_r = tx_bytes.saturating_sub(prev_tx) as f64 / dt;
                        snap.rx_rate = rx_r;
                        snap.tx_rate = tx_r;
                        push_hist(&mut rx_hist, rx_r);
                        push_hist(&mut tx_hist, tx_r);
                    }
                }
                prev_net = Some((net_dev, now, rx, tx_bytes));
            }
            snap.rx_history = rx_hist.iter().copied().collect();
            snap.tx_history = tx_hist.iter().copied().collect();

            // Refresh addresses & disk usage only when open (or on initial sample), every 4s.
            let is_open = active_flag.load(Ordering::Relaxed);
            if disks.is_empty() || (is_open && last_slow.elapsed() >= Duration::from_secs(4)) {
                addresses = read_ipv4_addresses();
                disks = read_disks();
                last_slow = Instant::now();
            }
            snap.addresses = addresses.clone();
            snap.disks = disks.clone();

            tx.emit(wrap(snap));
            thread::sleep(Duration::from_secs(2));
        }
    });
}

fn push_hist(buf: &mut VecDeque<f64>, val: f64) {
    if buf.len() >= HISTORY_CAP {
        buf.pop_front();
    }
    buf.push_back(val);
}

fn read_static_info() -> HostStaticInfo {
    let hostname = fs::read_to_string("/proc/sys/kernel/hostname")
        .map(|s| s.trim().to_owned())
        .unwrap_or_else(|_| "host".into());
    let kernel = fs::read_to_string("/proc/sys/kernel/osrelease")
        .map(|s| s.trim().to_owned())
        .unwrap_or_default();
    let nixos = fs::read_to_string("/run/current-system/nixos-version")
        .map(|s| s.trim().to_owned())
        .unwrap_or_default();
    let revision = Command::new("/run/current-system/sw/bin/nixos-version")
        .arg("--configuration-revision")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .unwrap_or_default();
    HostStaticInfo {
        hostname,
        kernel,
        nixos,
        revision,
    }
}

fn sample_cpu(prev: &mut HashMap<String, (u64, u64)>) -> (Option<f64>, Vec<f64>) {
    let Ok(text) = fs::read_to_string("/proc/stat") else {
        return (None, Vec::new());
    };
    let mut total_usage = None;
    let mut cores: Vec<(usize, f64)> = Vec::new();
    for line in text.lines() {
        if !line.starts_with("cpu") {
            break;
        }
        let mut parts = line.split_whitespace();
        let Some(name) = parts.next() else { continue };
        let nums: Vec<u64> = parts.filter_map(|p| p.parse().ok()).collect();
        if nums.len() < 4 {
            continue;
        }
        let idle = nums[3] + nums.get(4).copied().unwrap_or(0);
        let total: u64 = nums.iter().sum();
        if let Some(&(p_idle, p_total)) = prev.get(name)
            && total > p_total
        {
            let dt = (total - p_total) as f64;
            let di = idle.saturating_sub(p_idle) as f64;
            let busy = (1.0 - di / dt).clamp(0.0, 1.0);
            if name == "cpu" {
                total_usage = Some(busy);
            } else if let Some(idx) = name
                .strip_prefix("cpu")
                .and_then(|n| n.parse::<usize>().ok())
            {
                cores.push((idx, busy));
            }
        }
        prev.insert(name.to_owned(), (idle, total));
    }
    cores.sort_by_key(|(idx, _)| *idx);
    (total_usage, cores.into_iter().map(|(_, u)| u).collect())
}

fn read_avg_freq_ghz() -> f64 {
    let Ok(entries) = fs::read_dir("/sys/devices/system/cpu") else {
        return 0.0;
    };
    let mut sum = 0.0;
    let mut count = 0usize;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(s) = name.to_str() else { continue };
        if !s.starts_with("cpu") || !s[3..].bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let path = entry.path().join("cpufreq/scaling_cur_freq");
        if let Ok(raw) = fs::read_to_string(path)
            && let Ok(khz) = raw.trim().parse::<f64>()
            && khz > 0.0
        {
            sum += khz;
            count += 1;
        }
    }
    if count == 0 {
        0.0
    } else {
        sum / count as f64 / 1_000_000.0
    }
}

fn read_loadavg() -> String {
    fs::read_to_string("/proc/loadavg")
        .ok()
        .map(|s| s.split_whitespace().take(3).collect::<Vec<_>>().join(" "))
        .unwrap_or_default()
}

fn read_uptime() -> f64 {
    fs::read_to_string("/proc/uptime")
        .ok()
        .and_then(|s| s.split_whitespace().next()?.parse().ok())
        .unwrap_or(0.0)
}

fn read_meminfo() -> (u64, u64, u64, u64) {
    let Ok(text) = fs::read_to_string("/proc/meminfo") else {
        return (0, 0, 0, 0);
    };
    let mut mem_total = 0u64;
    let mut mem_avail = 0u64;
    let mut swap_total = 0u64;
    let mut swap_free = 0u64;
    for line in text.lines() {
        let Some((k, rest)) = line.split_once(':') else {
            continue;
        };
        let kb = rest
            .split_whitespace()
            .next()
            .and_then(|n| n.parse::<u64>().ok())
            .unwrap_or(0);
        let bytes = kb * 1024;
        match k {
            "MemTotal" => mem_total = bytes,
            "MemAvailable" => mem_avail = bytes,
            "SwapTotal" => swap_total = bytes,
            "SwapFree" => swap_free = bytes,
            _ => {}
        }
    }
    (
        mem_total,
        mem_total.saturating_sub(mem_avail),
        swap_total,
        swap_total.saturating_sub(swap_free),
    )
}

#[derive(Default)]
struct HwmonTemps {
    cpu: Option<f64>,
    gpu: Option<f64>,
    nvme: Option<f64>,
}

fn read_hwmon_temps() -> HwmonTemps {
    let mut out = HwmonTemps::default();
    let Ok(entries) = fs::read_dir("/sys/class/hwmon") else {
        return out;
    };
    for entry in entries.flatten() {
        let dir = entry.path();
        let Ok(driver) = fs::read_to_string(dir.join("name")) else {
            continue;
        };
        let driver = driver.trim();
        if !matches!(driver, "k10temp" | "coretemp" | "amdgpu" | "nvme") {
            continue;
        }
        let Ok(files) = fs::read_dir(&dir) else {
            continue;
        };
        for f in files.flatten() {
            let fname = f.file_name();
            let Some(name) = fname.to_str() else { continue };
            if !(name.starts_with("temp") && name.ends_with("_input")) {
                continue;
            }
            let prefix = name.trim_end_matches("_input");
            let label = fs::read_to_string(dir.join(format!("{prefix}_label")))
                .map(|s| s.trim().to_owned())
                .unwrap_or_else(|_| "temp".into());
            let Ok(milli) = fs::read_to_string(f.path())
                .ok()
                .and_then(|s| s.trim().parse::<f64>().ok())
                .ok_or(())
            else {
                continue;
            };
            let c = milli / 1000.0;
            if (driver == "k10temp" && label == "Tctl")
                || (driver == "coretemp" && label.starts_with("Package"))
            {
                out.cpu = Some(c);
            } else if driver == "amdgpu" && label == "edge" {
                out.gpu = Some(c);
            } else if driver == "nvme" && label == "Composite" {
                out.nvme = Some(c);
            }
        }
    }
    out
}

fn read_gpu_sysfs() -> Option<GpuStats> {
    let entries = fs::read_dir("/sys/class/drm").ok()?;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(s) = name.to_str() else { continue };
        if !s.starts_with("card") || !s[4..].bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let dev = entry.path().join("device");
        let busy_path = dev.join("gpu_busy_percent");
        if !busy_path.is_file() {
            continue;
        }
        let busy = read_num::<f64>(&busy_path)? / 100.0;
        let vram_used = read_num::<u64>(&dev.join("mem_info_vram_used")).unwrap_or(0);
        let vram_total = read_num::<u64>(&dev.join("mem_info_vram_total")).unwrap_or(0);
        return Some(GpuStats {
            busy: busy.clamp(0.0, 1.0),
            vram_used,
            vram_total,
            temp_c: None,
        });
    }
    None
}

fn read_battery() -> Option<BatteryStats> {
    let entries = fs::read_dir("/sys/class/power_supply").ok()?;
    for entry in entries.flatten() {
        let name = entry.file_name();
        if !name.to_string_lossy().starts_with("BAT") {
            continue;
        }
        let dir = entry.path();
        let percent = read_num::<u8>(&dir.join("capacity"))?;
        let status = fs::read_to_string(dir.join("status"))
            .map(|s| s.trim().to_owned())
            .unwrap_or_default();
        let volts = read_num::<f64>(&dir.join("voltage_now")).unwrap_or(0.0) / 1e6;
        let watts = read_num::<f64>(&dir.join("power_now"))
            .map(|p| p / 1e6)
            .unwrap_or_else(|| {
                read_num::<f64>(&dir.join("current_now")).unwrap_or(0.0) / 1e6 * volts
            });
        let energy = read_num::<f64>(&dir.join("energy_now"))
            .map(|e| e / 1e6)
            .unwrap_or_else(|| {
                read_num::<f64>(&dir.join("charge_now")).unwrap_or(0.0) / 1e6 * volts
            });
        let full = read_num::<f64>(&dir.join("energy_full"))
            .map(|e| e / 1e6)
            .unwrap_or_else(|| {
                read_num::<f64>(&dir.join("charge_full")).unwrap_or(0.0) / 1e6 * volts
            });
        let hours_left = if watts <= 0.1 {
            None
        } else if status == "Discharging" {
            Some((energy / watts).max(0.0))
        } else if status == "Charging" {
            Some(((full - energy).max(0.0)) / watts)
        } else {
            None
        };
        return Some(BatteryStats {
            percent: percent.min(100),
            status,
            watts,
            hours_left,
        });
    }
    None
}

fn read_default_route_dev() -> Option<String> {
    let text = fs::read_to_string("/proc/net/route").ok()?;
    for line in text.lines().skip(1) {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() >= 4 && f[1] == "00000000" {
            let flags = u32::from_str_radix(f[3], 16).unwrap_or(0);
            if flags & 0x1 != 0 {
                return Some(f[0].to_owned());
            }
        }
    }
    None
}

fn read_net_dev_bytes(target_dev: &str) -> Option<(u64, u64)> {
    let text = fs::read_to_string("/proc/net/dev").ok()?;
    for line in text.lines().skip(2) {
        let Some((dev, rest)) = line.split_once(':') else {
            continue;
        };
        if dev.trim() != target_dev {
            continue;
        }
        let nums: Vec<u64> = rest
            .split_whitespace()
            .filter_map(|n| n.parse().ok())
            .collect();
        if nums.len() >= 9 {
            return Some((nums[0], nums[8]));
        }
    }
    None
}

fn read_ipv4_addresses() -> Vec<(String, String)> {
    let Ok(out) = Command::new("ip").args(["-4", "-br", "addr"]).output() else {
        return Vec::new();
    };
    if !out.status.success() {
        return Vec::new();
    }
    let mut res = Vec::new();
    for line in String::from_utf8_lossy(&out.stdout).lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() >= 3 && f[0] != "lo" {
            let ip = f[2].split('/').next().unwrap_or(f[2]).to_owned();
            res.push((f[0].to_owned(), ip));
        }
    }
    res
}

fn read_disks() -> Vec<DiskStats> {
    let Ok(out) = Command::new("df")
        .args(["-B1", "--output=target,size,used", "/", "/boot"])
        .output()
    else {
        return Vec::new();
    };
    let mut seen = Vec::new();
    for line in String::from_utf8_lossy(&out.stdout).lines().skip(1) {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 3 {
            continue;
        }
        let mount = f[0].to_owned();
        if seen.iter().any(|d: &DiskStats| d.mount == mount) {
            continue;
        }
        if let (Ok(size), Ok(used)) = (f[1].parse::<u64>(), f[2].parse::<u64>()) {
            seen.push(DiskStats { mount, size, used });
        }
    }
    seen
}

fn read_num<T: std::str::FromStr>(path: &Path) -> Option<T> {
    fs::read_to_string(path).ok()?.trim().parse().ok()
}

// ---- Homelab report parsing (`COSMOS_LAB_CMD`) ---------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct LabHost {
    pub host: String,
    pub report: Option<LabReport>,
    pub error: Option<String>,
}

#[derive(Debug, Clone)]
pub struct LabReport {
    pub status: String,
    pub uptime_days: Option<f64>,
    pub prev_boot_crashed: bool,
    pub build_rev: String,
    pub build_dirty: bool,
    pub running_matches_latest: bool,
    pub build_at: String,
    pub cpu_temp_c: Option<f64>,
    pub nvme_temp_c: Option<f64>,
    pub load_1m: Option<f64>,
    pub load_ratio: Option<f64>,
    pub mem_used_gib: Option<f64>,
    pub mem_total_gib: Option<f64>,
    pub mem_ratio: Option<f64>,
    pub swap_used_gib: f64,
    pub disks: Vec<LabDisk>,
    pub services: Vec<LabService>,
    pub failed_units: Vec<String>,
    pub nvme_health: Vec<LabNvme>,
    pub has_btrfs: bool,
    pub btrfs_errors: u64,
    pub kernel_issues: usize,
    pub has_drift: bool,
    pub drift_ports: Vec<String>,
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct LabDisk {
    pub mount: String,
    pub used_gib: f64,
    pub total_gib: f64,
    pub used_fraction: f64,
}

#[derive(Debug, Clone)]
pub struct LabService {
    pub name: String,
    pub running: bool,
    pub failed: bool,
    pub trouble: u64,
}

#[derive(Debug, Clone)]
pub struct LabNvme {
    pub name: String,
    pub critical_warning: u64,
    pub media_errors: u64,
    pub percent_used: u64,
    pub low_spare: bool,
}

pub fn lab_command_path() -> Option<String> {
    std::env::var("COSMOS_LAB_CMD")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
}

pub fn run_lab_check(cmd: &str) -> Vec<LabHost> {
    let Ok(out) = Command::new(cmd).output() else {
        return Vec::new();
    };
    parse_lab_lines(&String::from_utf8_lossy(&out.stdout))
}

pub fn parse_lab_lines(text: &str) -> Vec<LabHost> {
    let mut hosts = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let Some(host) = val["host"].as_str().map(str::to_owned) else {
            continue;
        };
        let report = val
            .get("report")
            .filter(|v| v.is_object())
            .map(parse_report);
        let error = val["error"].as_str().map(str::to_owned);
        hosts.push(LabHost {
            host,
            report,
            error,
        });
    }
    hosts.sort_by(|a, b| a.host.cmp(&b.host));
    hosts
}

fn parse_report(r: &Value) -> LabReport {
    let sys = &r["system"];
    let hw = &r["hardware"];
    let build = &sys["last_rebuild"];

    let status = r["status"].as_str().unwrap_or("attn").to_owned();
    let uptime_days = sys["uptime_days"].as_f64();
    let prev_boot_crashed = hw["previous_boot"].is_object()
        && hw["previous_boot"]["ended_cleanly"].as_bool() == Some(false);

    let build_rev = build["revision"].as_str().unwrap_or("").to_owned();
    let build_dirty = build["uncommitted_changes"].as_bool().unwrap_or(false);
    let running_matches_latest = build["running_matches_latest"].as_bool().unwrap_or(true);
    let build_at = build["at"].as_str().unwrap_or("").to_owned();

    let cpu_temp_c = hottest_temp(&sys["cpu_temps_c"]);
    let nvme_temp_c = hottest_temp(&sys["nvme_temps_c"]);

    let load_1m = sys["load_average"]
        .as_array()
        .and_then(|a| a.first())
        .and_then(Value::as_f64);
    let threads = sys["cpu_threads"].as_f64().filter(|&n| n > 0.0);
    let load_ratio = match (load_1m, threads) {
        (Some(l), Some(t)) => Some((l / t).clamp(0.0, 1.0)),
        _ => None,
    };

    let (mem_used_gib, mem_total_gib, mem_ratio, swap_used_gib) = if sys["memory"].is_object() {
        let total = sys["memory"]["total_gib"].as_f64();
        let avail = sys["memory"]["available_gib"].as_f64();
        let avail_pct = sys["memory"]["available_percent"].as_f64();
        let used = match (total, avail) {
            (Some(t), Some(a)) => Some((t - a).max(0.0)),
            _ => None,
        };
        let ratio = avail_pct.map(|p| (1.0 - p / 100.0).clamp(0.0, 1.0));
        let swap = sys["memory"]["swap_used_gib"].as_f64().unwrap_or(0.0);
        (used, total, ratio, swap)
    } else {
        (None, None, None, 0.0)
    };

    let mut disks = Vec::new();
    if let Some(map) = sys["disks"].as_object() {
        let sorted: BTreeMap<&String, &Value> = map.iter().collect();
        for (mount, d) in sorted {
            let total = d["total_gib"].as_f64().unwrap_or(0.0);
            let free = d["free_gib"].as_f64().unwrap_or(0.0);
            let pct = d["used_percent"].as_f64().unwrap_or(0.0);
            disks.push(LabDisk {
                mount: mount.clone(),
                used_gib: (total - free).max(0.0),
                total_gib: total,
                used_fraction: (pct / 100.0).clamp(0.0, 1.0),
            });
        }
    }

    let mut services = Vec::new();
    if let Some(map) = r["services"]["services"].as_object() {
        let sorted: BTreeMap<&String, &Value> = map.iter().collect();
        for (name, s) in sorted {
            let state = s["state"].as_str().unwrap_or("");
            // The monitor says whether a unit is as it should be: a finished one-off job (a nightly backup) isn't running.
            let running = s["ok"].as_bool().unwrap_or(state == "active/running");
            let failed = state.starts_with("failed");
            let restarts = s["restarts"].as_u64().unwrap_or(0);
            let errors_24h = s["errors_24h"].as_u64().unwrap_or(0);
            services.push(LabService {
                name: name.clone(),
                running,
                failed,
                trouble: restarts + errors_24h,
            });
        }
    }

    let failed_units: Vec<String> = r["services"]["failed_units"]
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(|u| u.as_str().or_else(|| u["unit"].as_str()).map(str::to_owned))
                .collect()
        })
        .unwrap_or_default();

    let mut nvme_health = Vec::new();
    if let Some(map) = hw["nvme"].as_object() {
        let sorted: BTreeMap<&String, &Value> = map.iter().collect();
        for (name, n) in sorted {
            let cw = n["critical_warning"].as_u64().unwrap_or(0);
            let me = n["media_errors"].as_u64().unwrap_or(0);
            let pu = n["percent_used"].as_u64().unwrap_or(0);
            let spare = n["available_spare_percent"].as_u64().unwrap_or(100);
            let thresh = n["spare_threshold_percent"].as_u64().unwrap_or(0);
            nvme_health.push(LabNvme {
                name: name.clone(),
                critical_warning: cw,
                media_errors: me,
                percent_used: pu,
                low_spare: spare <= thresh && thresh > 0,
            });
        }
    }

    let mut has_btrfs = false;
    let mut btrfs_errors = 0u64;
    if let Some(map) = hw["btrfs_errors"].as_object()
        && !map.is_empty()
    {
        has_btrfs = true;
        for dev in map.values() {
            if let Some(counts) = dev.as_object() {
                for v in counts.values() {
                    btrfs_errors += v.as_u64().unwrap_or(0);
                }
            }
        }
    }

    let kernel_issues = hw["kernel_this_boot"]
        .as_object()
        .map(|m| m.len())
        .unwrap_or(0);

    let has_drift = r.get("config_drift").is_some_and(Value::is_object);
    let mut drift_ports = Vec::new();
    if let Some(ports) = r["config_drift"]["ports"].as_object() {
        let sorted: BTreeMap<&String, &Value> = ports.iter().collect();
        for (name, p) in sorted {
            if p["listening"].as_bool() == Some(false) {
                let port = p["port"].as_u64().unwrap_or(0);
                drift_ports.push(format!("{name} :{port} not listening"));
            }
        }
    }

    let warnings: Vec<String> = r["warnings"]
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default();

    LabReport {
        status,
        uptime_days,
        prev_boot_crashed,
        build_rev,
        build_dirty,
        running_matches_latest,
        build_at,
        cpu_temp_c,
        nvme_temp_c,
        load_1m,
        load_ratio,
        mem_used_gib,
        mem_total_gib,
        mem_ratio,
        swap_used_gib,
        disks,
        services,
        failed_units,
        nvme_health,
        has_btrfs,
        btrfs_errors,
        kernel_issues,
        has_drift,
        drift_ports,
        warnings,
    }
}

fn hottest_temp(val: &Value) -> Option<f64> {
    let map = val.as_object()?;
    map.values().filter_map(Value::as_f64).reduce(f64::max)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_homelab_json_lines() {
        let sample = r#"
{"host":"lugh","report":{"status":"ok","system":{"uptime_days":12.4,"cpu_threads":8,"load_average":[0.42],"memory":{"total_gib":32.0,"available_gib":20.0,"available_percent":62.5,"swap_used_gib":0.0},"disks":{"/":{"total_gib":500.0,"free_gib":320.0,"used_percent":36.0}}},"services":{"services":{"forgejo":{"state":"active/running","restarts":0,"errors_24h":0}},"failed_units":[]},"warnings":[]}}
{"host":"nabu","error":"ssh: Connection timed out"}
"#;
        let hosts = parse_lab_lines(sample);
        assert_eq!(hosts.len(), 2);
        assert_eq!(hosts[0].host, "lugh");
        let rep = hosts[0].report.as_ref().expect("report parsed");
        assert_eq!(rep.status, "ok");
        assert_eq!(rep.services.len(), 1);
        assert!(rep.services[0].running);
        assert_eq!(hosts[1].host, "nabu");
        assert!(hosts[1].report.is_none());
        assert_eq!(hosts[1].error.as_deref(), Some("ssh: Connection timed out"));
    }
}
