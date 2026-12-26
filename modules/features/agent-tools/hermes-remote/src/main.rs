//! What Hermes may do on a host. Two halves of one program:
//!
//! - Without arguments it is the forced command of the `hermes-diag` SSH account: it passes one request, read from
//!   standard input, to the root helper's socket and prints the answer. It runs nothing itself, so the account can
//!   do nothing the helper doesn't allow.
//! - With `--root` it is that helper, one instance per connection (hermes-remote-root@.service). It checks the request
//!   and carries it out: named checks and approved commands as `hermes-run` (who may read the journal and nothing
//!   privileged, and can't reach the socket, so a command can't climb back to root), file reads, the decision
//!   model's short list of fixes and the owner's approved commands as root.
//!
//! Which requests are allowed when (the approval ladder) is decided on lugh by the hosts tool, the only holder of
//! the account's key. Everything that leaves goes through redaction first.

mod files;
mod redact;
mod service;
mod workloads;

use std::ffi::CString;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::LazyLock;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use regex::Regex;
use serde::{Deserialize, Serialize};

const SOCKET: &str = "/run/hermes-remote/root.sock";
const MAX_REQUEST: u64 = 64 * 1024;
/// What one answer may carry: enough for a long log or a config file, little enough for the model's context.
const MAX_OUTPUT: usize = 64 * 1024;
const PATH: &str = "/run/wrappers/bin:/run/current-system/sw/bin";
const RUN_USER: &str = "hermes-run";
const CHECK_TIME: Duration = Duration::from_secs(60);
const ROOT_TIME: Duration = Duration::from_secs(300);

#[derive(Deserialize, Serialize, Debug)]
#[serde(tag = "op", rename_all = "kebab-case")]
enum Request {
    Service {
        action: String,
        unit: String,
    },
    /// A named check (see `check_steps`).
    Check {
        name: String,
        unit: Option<String>,
        lines: Option<u32>,
        since: Option<String>,
        device: Option<String>,
        mount: Option<String>,
        container: Option<String>,
    },
    /// A file under /etc or /var/lib, or a folder's listing.
    Read {
        path: String,
    },
    /// A shell command the decision model or the owner approved, as `hermes-run`.
    Run {
        command: String,
    },
    /// The decision model's short list: restart (or rerun) or reset a unit that has failed.
    Fix {
        action: String,
        unit: String,
    },
    /// A shell command as root, approved by the owner.
    Root {
        command: String,
    },
}

#[derive(Serialize, Default)]
struct Response {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    exit: Option<i32>,
    output: String,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    truncated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

fn main() {
    if std::env::args().nth(1).as_deref() == Some("--workloads") {
        match workloads::sample() {
            Ok(report) => println!("{report}"),
            Err(_) => std::process::exit(1),
        }
        return;
    }
    let root = std::env::args().nth(1).as_deref() == Some("--root");
    if let Err(e) = if root { serve() } else { relay() } {
        eprintln!("hermes-remote: {e:#}");
        std::process::exit(1);
    }
}

fn read_request() -> Result<Vec<u8>> {
    let mut request = Vec::new();
    std::io::stdin()
        .take(MAX_REQUEST + 1)
        .read_to_end(&mut request)?;
    if request.len() as u64 > MAX_REQUEST {
        bail!("the request is over {MAX_REQUEST} bytes");
    }
    Ok(request)
}

/// The SSH side: standard input to the helper, its answer to standard output.
fn relay() -> Result<()> {
    let request = read_request()?;
    let mut socket = UnixStream::connect(SOCKET).context("the root helper's socket")?;
    socket.write_all(&request)?;
    socket.shutdown(std::net::Shutdown::Write)?;
    std::io::copy(&mut socket, &mut std::io::stdout().lock())?;
    Ok(())
}

/// The root side: one request from the socket, one answer back. Each request goes to the journal, so what the agent
/// did on a host can be read there (and in Loki) whatever the agent's own record says.
fn serve() -> Result<()> {
    let raw = read_request()?;
    let response = match serde_json::from_slice::<Request>(&raw) {
        Ok(request) => {
            eprintln!("request: {}", serde_json::to_string(&request)?);
            handle(request).unwrap_or_else(|e| Response {
                error: Some(format!("{e:#}")),
                ..Default::default()
            })
        }
        Err(e) => Response {
            error: Some(format!("not a request: {e}")),
            ..Default::default()
        },
    };
    eprintln!(
        "answer: ok={} exit={:?} bytes={}{}",
        response.ok,
        response.exit,
        response.output.len(),
        response
            .error
            .as_deref()
            .map(|e| format!(" error={e}"))
            .unwrap_or_default()
    );
    let mut out = std::io::stdout().lock();
    serde_json::to_writer(&mut out, &response)?;
    out.write_all(b"\n")?;
    Ok(())
}

#[derive(Clone, Copy, PartialEq)]
enum As {
    Root,
    Run,
}

struct Step {
    argv: Vec<String>,
    who: As,
    /// Keep only the first lines (ps, sorted).
    head: Option<usize>,
    /// Leave out quietly when the program isn't on this host (GPU and sensor tools).
    optional: bool,
}

fn step(who: As, argv: &[&str]) -> Step {
    Step {
        argv: argv.iter().map(|s| s.to_string()).collect(),
        who,
        head: None,
        optional: false,
    }
}

static UNIT: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^[A-Za-z0-9@_:\\][A-Za-z0-9@._:\\\-]{0,199}$").unwrap());
static SINCE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^[A-Za-z0-9 :+.\-]{1,40}$").unwrap());
static DEVICE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^(sd[a-z]{1,2}|nvme[0-9]{1,2}(n[0-9]{1,2})?|hd[a-z])$").unwrap());
static MOUNT: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"^/[A-Za-z0-9/_.\-]{0,200}$").unwrap());

fn need<'a>(what: &str, value: &'a Option<String>, pattern: &Regex) -> Result<&'a str> {
    let Some(value) = value.as_deref() else {
        bail!("this check needs {what}")
    };
    if !pattern.is_match(value) || value.contains("..") {
        bail!("{what} {value:?} isn't a valid name");
    }
    Ok(value)
}

const CHECKS: &str = "overview, failed, status, show, cat, logs, errors, kernel, boots, timers, services, disk, \
                      mounts, memory, processes, workloads, network, gpu, sensors, system, containers, container-logs, drives, \
                      smart, bcachefs";

/// The named checks: each a fixed command, with only validated names filled in, never a shell.
fn check_steps(request: &Request) -> Result<Vec<Step>> {
    let Request::Check {
        name,
        unit,
        lines,
        since,
        device,
        mount,
        container,
    } = request
    else {
        unreachable!()
    };
    let lines = lines.unwrap_or(200).clamp(1, 2000).to_string();
    let since = match since {
        Some(_) => Some(format!("--since={}", need("since", since, &SINCE)?)),
        None => None,
    };
    let journal = |filter: &[&str]| {
        let mut argv = vec!["journalctl", "--no-pager", "-o", "short-iso", "-n", &lines];
        argv.extend_from_slice(filter);
        if let Some(since) = &since {
            argv.push(since);
        }
        step(As::Run, &argv)
    };
    let head = |mut s: Step, n| {
        s.head = Some(n);
        s
    };
    let optional = |mut s: Step| {
        s.optional = true;
        s
    };
    let pseudo = [
        "-x", "tmpfs", "-x", "devtmpfs", "-x", "efivarfs", "-x", "overlay",
    ];
    Ok(match name.as_str() {
        "overview" => vec![
            step(As::Run, &["uptime"]),
            step(As::Run, &["nixos-version"]),
            step(
                As::Run,
                &[
                    "systemctl",
                    "list-units",
                    "--failed",
                    "--no-pager",
                    "--plain",
                    "--no-legend",
                ],
            ),
            step(As::Run, &[&["df", "-h"][..], &pseudo].concat()),
            step(As::Run, &["free", "-h"]),
        ],
        "failed" => vec![step(
            As::Run,
            &[
                "systemctl",
                "list-units",
                "--failed",
                "--all",
                "--no-pager",
                "--plain",
            ],
        )],
        "status" => {
            let unit = need("a unit", unit, &UNIT)?;
            vec![step(
                As::Run,
                &[
                    "systemctl",
                    "status",
                    "--no-pager",
                    "--full",
                    "--lines=30",
                    "--",
                    unit,
                ],
            )]
        }
        "show" => vec![step(
            As::Run,
            &[
                "systemctl",
                "show",
                "--no-pager",
                "--",
                need("a unit", unit, &UNIT)?,
            ],
        )],
        "cat" => vec![step(
            As::Run,
            &[
                "systemctl",
                "cat",
                "--no-pager",
                "--",
                need("a unit", unit, &UNIT)?,
            ],
        )],
        "logs" => vec![journal(&["-u", need("a unit", unit, &UNIT)?])],
        "errors" => vec![journal(if since.is_some() {
            &["-p", "err"]
        } else {
            &["-p", "err", "-b"]
        })],
        "kernel" => vec![journal(&["-k"])],
        "boots" => vec![head(
            step(
                As::Run,
                &["journalctl", "--no-pager", "--list-boots", "--reverse"],
            ),
            15,
        )],
        "timers" => vec![step(
            As::Run,
            &["systemctl", "list-timers", "--all", "--no-pager"],
        )],
        "services" => {
            vec![step(
                As::Run,
                &[
                    "systemctl",
                    "list-units",
                    "--type=service",
                    "--all",
                    "--no-pager",
                    "--plain",
                ],
            )]
        }
        "disk" => vec![
            step(As::Run, &[&["df", "-hT"][..], &pseudo].concat()),
            step(
                As::Run,
                &["lsblk", "-o", "NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS"],
            ),
        ],
        "mounts" => vec![step(
            As::Run,
            &["findmnt", "--real", "-lo", "TARGET,SOURCE,FSTYPE,OPTIONS"],
        )],
        "memory" => vec![
            step(As::Run, &["free", "-h"]),
            head(
                step(
                    As::Run,
                    &["ps", "-eo", "pid,user,rss,etime,comm", "--sort=-rss"],
                ),
                20,
            ),
        ],
        "workloads" => vec![step(As::Run, &["hermes-remote", "--workloads"])],
        "processes" => vec![
            step(As::Run, &["uptime"]),
            head(
                step(
                    As::Run,
                    &[
                        "ps",
                        "-eo",
                        "pid,user,%cpu,%mem,etime,stat,comm",
                        "--sort=-%cpu",
                    ],
                ),
                30,
            ),
        ],
        "network" => vec![
            step(As::Run, &["ip", "-br", "addr"]),
            step(As::Run, &["ip", "route"]),
            step(As::Run, &["ss", "-tuln"]),
        ],
        "gpu" => vec![
            optional(step(As::Run, &["cosmos-xe"])),
            optional(step(As::Run, &["nvidia-smi"])),
            optional(step(
                As::Run,
                &[
                    "rocm-smi",
                    "--showuse",
                    "--showmemuse",
                    "--showtemp",
                    "--showpower",
                ],
            )),
            optional(step(As::Run, &["xpu-smi", "discovery"])),
        ],
        "sensors" => vec![optional(step(As::Run, &["sensors"]))],
        "system" => vec![
            step(As::Run, &["nixos-version", "--json"]),
            step(
                As::Run,
                &["readlink", "/run/current-system", "/run/booted-system"],
            ),
            head(
                step(
                    As::Run,
                    &[
                        "ls",
                        "-lt",
                        "--time-style=long-iso",
                        "/nix/var/nix/profiles",
                    ],
                ),
                8,
            ),
        ],
        "containers" => vec![step(
            As::Root,
            &[
                "podman",
                "ps",
                "--all",
                "--format",
                "{{.Names}}\t{{.Status}}\t{{.Image}}",
            ],
        )],
        "container-logs" => vec![step(
            As::Root,
            &[
                "podman",
                "logs",
                "--tail",
                &lines,
                "--timestamps",
                "--",
                need("a container", container, &UNIT)?,
            ],
        )],
        "drives" => vec![step(As::Root, &["smartctl", "--scan"])],
        "smart" => {
            let device = format!("/dev/{}", need("a device (sda, nvme0)", device, &DEVICE)?);
            vec![step(
                As::Root,
                &["smartctl", "-H", "-A", "-l", "error", &device],
            )]
        }
        "bcachefs" => vec![step(
            As::Root,
            &[
                "bcachefs",
                "fs",
                "usage",
                "-h",
                need("a mount", mount, &MOUNT)?,
            ],
        )],
        other => bail!("no check named {other:?}; the checks are {CHECKS}"),
    })
}

fn find_program(name: &str) -> Option<PathBuf> {
    PATH.split(':')
        .map(|dir| PathBuf::from(dir).join(name))
        .find(|path| path.is_file())
}

fn run_ids() -> Result<(libc::uid_t, libc::gid_t, Vec<libc::gid_t>)> {
    let user = CString::new(RUN_USER)?;
    // SAFETY: getpwnam and getgrnam return null or a pointer into static storage, read at once, single-threaded.
    let pw = unsafe { libc::getpwnam(user.as_ptr()) };
    if pw.is_null() {
        bail!("no user {RUN_USER}");
    }
    let (uid, gid) = unsafe { ((*pw).pw_uid, (*pw).pw_gid) };
    let journal = CString::new("systemd-journal")?;
    let group = unsafe { libc::getgrnam(journal.as_ptr()) };
    let mut groups = vec![gid];
    if !group.is_null() {
        groups.push(unsafe { (*group).gr_gid });
    }
    Ok((uid, gid, groups))
}

/// Up to 1 MB of a pipe; the rest is read and dropped, so the command never blocks on a full pipe.
fn read_capped(mut pipe: impl Read) -> (Vec<u8>, bool) {
    let mut kept = Vec::new();
    let _ = (&mut pipe).take(1 << 20).read_to_end(&mut kept);
    let more = std::io::copy(&mut pipe, &mut std::io::sink()).unwrap_or(0) > 0;
    (kept, more)
}

struct Ran {
    exit: Option<i32>,
    text: String,
    cut: bool,
}

/// Runs one command without a shell (unless argv is bash -c), in a session of its own so a timeout kills all of it.
fn execute(argv: &[String], who: As, timeout: Duration) -> Result<Ran> {
    // Re-enter only the fixed sampler after the child drops privileges.
    let program = if argv == ["hermes-remote", "--workloads"] && who == As::Run {
        std::env::current_exe()?
    } else {
        find_program(&argv[0])
            .with_context(|| format!("{} isn't installed on this host", argv[0]))?
    };
    let mut command = Command::new(program);
    command
        .args(&argv[1..])
        .env_clear()
        .env("PATH", PATH)
        .env("LANG", "C.UTF-8")
        .env("TERM", "dumb")
        .env("SYSTEMD_PAGER", "")
        .env("SYSTEMD_COLORS", "0")
        .env("HOME", "/var/empty")
        .current_dir("/")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let ids = if who == As::Run {
        Some(run_ids()?)
    } else {
        None
    };
    // SAFETY: only async-signal-safe calls between fork and exec.
    unsafe {
        command.pre_exec(move || {
            let check = |r: libc::c_int| {
                if r < 0 {
                    Err(std::io::Error::last_os_error())
                } else {
                    Ok(())
                }
            };
            check(libc::setsid())?;
            if let Some((uid, gid, groups)) = &ids {
                check(libc::setgroups(groups.len() as _, groups.as_ptr()))?;
                check(libc::setgid(*gid))?;
                check(libc::setuid(*uid))?;
                // No setuid program (sudo, the wrappers) can give it back.
                check(libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0))?;
            }
            Ok(())
        });
    }
    let mut child = command.spawn()?;
    let (stdout, stderr) = (child.stdout.take().unwrap(), child.stderr.take().unwrap());
    let readers = (
        std::thread::spawn(move || read_capped(stdout)),
        std::thread::spawn(move || read_capped(stderr)),
    );
    let deadline = Instant::now() + timeout;
    let group = -(child.id() as libc::pid_t);
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break Some(status);
        }
        if Instant::now() >= deadline {
            break None;
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    // Whatever it left running would hold the pipes open.
    unsafe { libc::kill(group, libc::SIGKILL) };
    let _ = child.wait();
    let ((out, out_more), (err, err_more)) = (readers.0.join().unwrap(), readers.1.join().unwrap());
    let mut text = String::from_utf8_lossy(&out).into_owned();
    if !err.is_empty() {
        text += if text.is_empty() { "" } else { "\n" };
        text += &String::from_utf8_lossy(&err);
    }
    if status.is_none() {
        text += &format!("\n[stopped after {} s]", timeout.as_secs());
    }
    Ok(Ran {
        exit: status.and_then(|s| s.code()),
        text,
        cut: out_more || err_more,
    })
}

fn shell(command: &str) -> Vec<String> {
    vec!["bash".into(), "-c".into(), command.into()]
}

fn finish(text: String, exit: Option<i32>, cut: bool) -> Response {
    let mut output = redact::redact(&text);
    let mut truncated = cut;
    if output.len() > MAX_OUTPUT {
        let mut end = MAX_OUTPUT;
        while !output.is_char_boundary(end) {
            end -= 1;
        }
        output.truncate(end);
        truncated = true;
    }
    Response {
        ok: exit == Some(0),
        exit,
        output,
        truncated,
        error: None,
    }
}

fn handle(request: Request) -> Result<Response> {
    match &request {
        Request::Check { .. } => {
            let steps = check_steps(&request)?;
            let several = steps.len() > 1;
            let (mut text, mut last, mut cut, mut ran) = (String::new(), Some(0), false, 0);
            for step in steps {
                if step.optional && find_program(&step.argv[0]).is_none() {
                    continue;
                }
                let r = execute(&step.argv, step.who, CHECK_TIME)?;
                let body = match step.head {
                    Some(n) => r.text.lines().take(n).collect::<Vec<_>>().join("\n"),
                    None => r.text,
                };
                if several {
                    text += &format!("$ {}\n", step.argv.join(" "));
                }
                text += body.trim_end();
                text += "\n";
                if several {
                    text += "\n";
                }
                // systemctl status answers 3 for a stopped unit: that is information, not failure.
                if r.exit != Some(0) && !(step.argv[1] == "status" && r.exit == Some(3)) {
                    last = r.exit;
                }
                cut |= r.cut;
                ran += 1;
            }
            if ran == 0 {
                text = "none of this check's tools is installed on this host".into();
            }
            Ok(finish(text, last, cut))
        }
        Request::Read { path } => {
            let real = files::check(path)?;
            let note = if real.as_os_str() != path.as_str() {
                format!("({} → {})\n", path, real.display())
            } else {
                String::new()
            };
            if real.is_dir() {
                let argv = ["ls", "-la", "--time-style=long-iso", "--"].map(String::from);
                let r = execute(
                    &[&argv[..], &[real.display().to_string()]].concat(),
                    As::Root,
                    CHECK_TIME,
                )?;
                return Ok(finish(note + &r.text, r.exit, r.cut));
            }
            let (text, size) = files::read_text(&real, MAX_OUTPUT)?;
            Ok(finish(note + &text, Some(0), size as usize > MAX_OUTPUT))
        }
        Request::Run { command } => {
            let r = execute(&shell(command), As::Run, CHECK_TIME)?;
            Ok(finish(r.text, r.exit, r.cut))
        }
        Request::Root { command } => {
            let r = execute(&shell(command), As::Root, ROOT_TIME)?;
            Ok(finish(r.text, r.exit, r.cut))
        }
        Request::Service { action, unit } => service::manage(&action, &unit),
        Request::Fix { action, unit } => fix(action, unit),
    }
}

/// The decision model may only touch a unit that has already failed: restarting it (which, for a timer's job, runs
/// it again) or clearing its failed state. Anything else is the owner's to approve, as a root command.
fn fix(action: &str, unit: &str) -> Result<Response> {
    if !UNIT.is_match(unit) {
        bail!("{unit:?} isn't a unit name");
    }
    if unit.ends_with(".timer") {
        bail!("a timer's job is its service: name the .service to run it again");
    }
    let systemctl = |args: &[&str]| {
        let argv: Vec<String> = ["systemctl"]
            .iter()
            .chain(args)
            .map(|s| s.to_string())
            .collect();
        execute(&argv, As::Root, CHECK_TIME)
    };
    let state = systemctl(&["show", "-p", "ActiveState", "--value", "--", unit])?
        .text
        .trim()
        .to_string();
    if state != "failed" {
        bail!("{unit} is {state}, not failed: only a failed unit can be fixed this way");
    }
    let r = match action {
        // Not waiting for the job: a timer's job (a backup) can run for hours.
        "restart" => systemctl(&["restart", "--no-block", "--", unit])?,
        "reset-failed" => systemctl(&["reset-failed", "--", unit])?,
        other => bail!("{other:?} isn't a fix: restart or reset-failed"),
    };
    if r.exit != Some(0) {
        return Ok(finish(r.text, r.exit, r.cut));
    }
    std::thread::sleep(Duration::from_secs(5));
    let after = systemctl(&["status", "--no-pager", "--full", "--lines=15", "--", unit])?;
    Ok(finish(
        format!("{action} {unit}: done. Five seconds later:\n{}", after.text),
        Some(0),
        after.cut,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn check(name: &str, unit: Option<&str>) -> Result<Vec<Step>> {
        check_steps(&Request::Check {
            name: name.into(),
            unit: unit.map(String::from),
            lines: None,
            since: None,
            device: None,
            mount: None,
            container: None,
        })
    }

    #[test]
    fn workload_sampler_is_a_fixed_unprivileged_step() {
        let steps = check("workloads", None).unwrap();
        assert_eq!(steps.len(), 1);
        assert!(steps[0].who == As::Run);
        assert_eq!(steps[0].argv, ["hermes-remote", "--workloads"]);
    }

    #[test]
    fn units_are_names_not_options_or_commands() {
        assert!(check("status", Some("sonarr.service")).is_ok());
        assert!(
            check(
                "status",
                Some("systemd-fsck@dev-disk-by\\x2dlabel-nix.service")
            )
            .is_ok()
        );
        assert!(check("status", Some("--help")).is_err());
        assert!(check("status", Some("a;reboot")).is_err());
        assert!(check("status", Some("a b")).is_err());
        assert!(check("status", None).is_err());
        assert!(check("nonsense", None).is_err());
    }

    #[test]
    fn requests_parse_as_the_hosts_tool_sends_them() {
        let r: Request =
            serde_json::from_str(r#"{"op":"check","name":"logs","unit":"sonarr","lines":50}"#)
                .unwrap();
        assert!(matches!(r, Request::Check { .. }));
        let r: Request =
            serde_json::from_str(r#"{"op":"fix","action":"reset-failed","unit":"x.service"}"#)
                .unwrap();
        assert!(matches!(r, Request::Fix { .. }));
        assert!(serde_json::from_str::<Request>(r#"{"op":"format-disk"}"#).is_err());
    }

    #[test]
    fn devices_and_mounts() {
        assert!(DEVICE.is_match("nvme0n1") && DEVICE.is_match("sda") && !DEVICE.is_match("../sda"));
        assert!(MOUNT.is_match("/tank") && !MOUNT.is_match("tank"));
    }
}
