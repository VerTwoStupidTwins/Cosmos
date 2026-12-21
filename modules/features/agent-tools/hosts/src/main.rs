//! Hermes' way onto the hosts, as an MCP server over stdio, run as its own user (hermes-hosts): the only holder of the
//! key to each host's hermes-diag account (base/hermes-remote.nix), so Hermes can't go around the rules
//! here even with a shell of its own. The approval ladder:
//!
//! - Named checks and file reads run at once (the allow-list).
//! - Any other command, run as the unprivileged hermes-run, goes to the decision model: APPROVE runs it, DENY refuses,
//!   ESCALATE (or no answer) asks the owner.
//! - Fixing a failed unit (restart, which reruns a timer's job, or reset-failed): the decision model may approve it
//!   alone, twice per unit per day and never for the units in `policy`; otherwise the owner decides.
//! - Root commands: the decision model screens out what it denies, and the owner approves the rest.
//!
//! The owner decides through decide() in this tool's database, which the agent can't reach. Every command and every
//! request goes on record there, and as a step in the incident it belongs to.

mod db;
mod policy;

use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use clap::Parser;
use rmcp::{
    ServerHandler, ServiceExt,
    handler::server::{router::tool::ToolRouter, wrapper::Parameters},
    model::{CallToolResult, Implementation, ServerCapabilities, ServerConfig},
    schemars, tool, tool_handler, tool_router,
    transport::stdio,
};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;

#[derive(Parser)]
struct Args {
    /// This tool's database (approvals, commands), as hermes-hosts over the local socket.
    #[arg(long, default_value = "host=/run/postgresql dbname=hermes_hosts")]
    database: String,
    /// The incident log, for steps.
    #[arg(long, default_value = "host=/run/postgresql dbname=incidents")]
    incidents: String,
    /// A role that may read this tool's record (Grafana's).
    #[arg(long)]
    reader: Option<String>,
    /// Roles that may decide approvals (the owner's login; later the chat bridge).
    #[arg(long)]
    approver: Vec<String>,
    /// The hosts it may reach, by name.
    #[arg(long = "host", required = true)]
    hosts: Vec<String>,
    /// Appended to a host's name to reach it.
    #[arg(long, default_value = ".netbird.cloud")]
    domain: String,
    #[arg(long, default_value = "hermes-diag")]
    user: String,
    /// The key to hermes-diag.
    #[arg(long)]
    key: Option<String>,
    /// The decision model's OpenAI-style endpoint (the approval adapter on nabu).
    #[arg(long, default_value = "http://nabu.netbird.cloud:8080/v1")]
    decision: String,
    #[arg(long, default_value = "approval")]
    decision_model: String,
    /// Only bring the schema up to date and grant the roles, then exit.
    #[arg(long)]
    migrate_only: bool,
}

fn ok(value: Value) -> CallToolResult {
    CallToolResult::structured(value)
}

fn or_error(result: Result<Value>) -> CallToolResult {
    result.map_or_else(|e| ok(json!({ "error": format!("{e:#}") })), ok)
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Verdict {
    Approve,
    Deny,
    Escalate,
}

impl Verdict {
    fn word(self) -> &'static str {
        match self {
            Verdict::Approve => "APPROVE",
            Verdict::Deny => "DENY",
            Verdict::Escalate => "ESCALATE",
        }
    }
}

fn verdict(answer: &str) -> Verdict {
    let word = answer
        .trim()
        .trim_matches(|c: char| !c.is_ascii_alphabetic())
        .to_ascii_uppercase();
    match word.as_str() {
        "APPROVE" => Verdict::Approve,
        "DENY" => Verdict::Deny,
        _ => Verdict::Escalate,
    }
}

/// How a request reads to the owner and the decision model.
fn describe(request: &Value) -> String {
    let field = |name: &str| request[name].as_str().unwrap_or("").to_string();
    match field("op").as_str() {
        "check" => {
            let mut text = format!("check {}", field("name"));
            for name in ["unit", "since", "device", "mount", "container"] {
                if let Some(v) = request[name].as_str() {
                    text += &format!(" {name}={v}");
                }
            }
            if let Some(n) = request["lines"].as_u64() {
                text += &format!(" lines={n}");
            }
            text
        }
        "read" => format!("read {}", field("path")),
        "fix" => format!("systemctl {} {}", field("action"), field("unit")),
        "run" | "root" => field("command"),
        other => other.to_string(),
    }
}

fn outcome(answer: &Value) -> &'static str {
    if answer["ok"].as_bool() == Some(true) {
        "ok"
    } else {
        "failed"
    }
}

fn brief(answer: &Value) -> String {
    if let Some(error) = answer["error"].as_str() {
        return error.lines().next().unwrap_or("").to_string();
    }
    let bytes = answer["output"].as_str().map_or(0, str::len);
    match answer["exit"].as_i64() {
        Some(0) => format!("ok, {bytes} bytes"),
        Some(code) => format!("exit {code}, {bytes} bytes"),
        None => "no exit status".into(),
    }
}

#[derive(Clone)]
struct Hosts {
    args: Arc<Args>,
    http: reqwest::Client,
    tool_router: ToolRouter<Self>,
}

impl Hosts {
    fn host<'a>(&self, host: &'a str) -> Result<&'a str> {
        if !self.args.hosts.iter().any(|h| h == host) {
            bail!(
                "{host:?} isn't one of the hosts: {}",
                self.args.hosts.join(", ")
            );
        }
        Ok(host)
    }

    /// One request to a host's hermes-remote over SSH.
    async fn send(&self, host: &str, request: &Value) -> Result<Value> {
        let mut ssh = tokio::process::Command::new("ssh");
        // IPv4 only: NetBird gives each peer an IPv6 address too, and hermes-diag's key accepts only lugh's NetBird IPv4
        // address (base/hermes-remote.nix), so a connection over IPv6 is refused.
        ssh.args([
            "-4",
            "-F",
            "/dev/null",
            "-T",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=10",
        ])
        .args([
            "-o",
            "ServerAliveInterval=15",
            "-o",
            "ServerAliveCountMax=3",
            "-o",
            "StrictHostKeyChecking=yes",
        ])
        .args([
            "-o",
            "UserKnownHostsFile=/dev/null",
            "-o",
            "GlobalKnownHostsFile=/etc/ssh/ssh_known_hosts",
        ]);
        if let Some(key) = &self.args.key {
            ssh.args(["-o", "IdentitiesOnly=yes", "-i", key]);
        }
        ssh.arg(format!("{}@{host}{}", self.args.user, self.args.domain))
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true);
        let mut child = ssh.spawn().context("ssh")?;
        let mut stdin = child.stdin.take().unwrap();
        stdin.write_all(&serde_json::to_vec(request)?).await?;
        drop(stdin);
        // hermes-remote stops a root command at 300 s.
        let output = tokio::time::timeout(Duration::from_secs(360), child.wait_with_output())
            .await
            .with_context(|| format!("{host} didn't answer in 6 minutes"))??;
        if output.status.code() == Some(255) {
            let why = String::from_utf8_lossy(&output.stderr);
            bail!(
                "{host} is unreachable (off, asleep, or not rebuilt with hermes-remote yet): {}",
                why.trim()
            );
        }
        serde_json::from_slice(&output.stdout).with_context(|| {
            format!(
                "{host} answered oddly: {}",
                String::from_utf8_lossy(&output.stderr).trim()
            )
        })
    }

    /// The decision model's verdict; anything but a clear answer is ESCALATE (the owner decides).
    async fn decide(&self, flag: &str, command: &str) -> (Verdict, String) {
        let body = json!({
            "model": self.args.decision_model,
            "messages": [{ "role": "user", "content": format!("flagged as: {flag}\n<command>\n{command}\n</command>") }],
            "max_tokens": 8,
            "temperature": 0,
        });
        let url = format!(
            "{}/chat/completions",
            self.args.decision.trim_end_matches('/')
        );
        let answer = async {
            let reply: Value = self
                .http
                .post(&url)
                .json(&body)
                .timeout(Duration::from_secs(60))
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
            anyhow::Ok(
                reply["choices"][0]["message"]["content"]
                    .as_str()
                    .unwrap_or("")
                    .to_string(),
            )
        }
        .await;
        match answer {
            Ok(text) => (verdict(&text), text.trim().to_string()),
            Err(e) => (
                Verdict::Escalate,
                format!("no answer from the decision model: {e:#}"),
            ),
        }
    }

    async fn record(&self, command: &db::Command<'_>, answer: &Value) {
        let result = async {
            let client = db::connect(&self.args.database).await?;
            db::record(&client, command, answer).await
        }
        .await;
        if let Err(e) = result {
            eprintln!("hosts: recording {}: {e:#}", command.command);
        }
    }

    async fn step(&self, step: db::Step<'_>) {
        let result = async {
            let client = db::connect(&self.args.incidents).await?;
            db::step(&client, &step).await
        }
        .await;
        if let Err(e) = result {
            eprintln!("hosts: a step in incident #{}: {e:#}", step.incident_id);
        }
    }

    /// Runs a request that is allowed, and puts it on record and in the incident.
    #[allow(clippy::too_many_arguments)]
    async fn carry_out(
        &self,
        host: &str,
        kind: &str,
        request: &Value,
        why: Option<&str>,
        incident_id: Option<i64>,
        approved_by: &str,
        approval_id: Option<i64>,
    ) -> Result<Value> {
        let command = describe(request);
        let unit = request["unit"].as_str().map(policy::unit_name);
        let unit = if kind == "fix" { unit } else { None };
        let mut answer = self.send(host, request).await?;
        let entry = db::Command {
            host,
            kind,
            command: &command,
            unit: unit.as_deref(),
            why,
            incident_id,
            approved_by,
            approval_id,
        };
        self.record(&entry, &answer).await;
        if let Some(incident_id) = incident_id {
            let summary = format!("{command} on {host} ({approved_by}): {}", brief(&answer));
            self.step(db::Step {
                incident_id,
                kind: if matches!(kind, "fix" | "root") {
                    "action"
                } else {
                    "command"
                },
                summary: &summary,
                host,
                target: unit.as_deref().or(request["path"].as_str()),
                command: &command,
                approved_by,
                outcome: outcome(&answer),
            })
            .await;
        }
        answer["host"] = json!(host);
        answer["approved_by"] = json!(approved_by);
        Ok(answer)
    }

    /// A request for the owner: on record, in the incident, and its number back to the agent.
    #[allow(clippy::too_many_arguments)]
    async fn ask_owner(
        &self,
        host: &str,
        kind: &str,
        request: &Value,
        why: &str,
        incident_id: Option<i64>,
        decision: &str,
        reason: &str,
    ) -> Result<Value> {
        let command = describe(request);
        let client = db::connect(&self.args.database).await?;
        let id = db::ask(
            &client,
            &db::Ask {
                host,
                kind,
                request,
                command: &command,
                why,
                incident_id,
                decision,
            },
        )
        .await?;
        if let Some(incident_id) = incident_id {
            let summary =
                format!("asked the owner (request #{id}) to approve {command} on {host}: {reason}");
            self.step(db::Step {
                incident_id,
                kind: "approval",
                summary: &summary,
                host,
                target: request["unit"].as_str(),
                command: &command,
                approved_by: "none",
                outcome: "pending",
            })
            .await;
        }
        Ok(json!({
            "status": "waiting for the owner",
            "request": id,
            "host": host,
            "command": command,
            "reason": reason,
            "decision_model": decision,
            "next": format!("Tell the owner request #{id} is waiting (they answer with hermes-approve {id}), then call \
                             approval with id {id} to see the decision; once approved, that call runs it."),
        }))
    }

    async fn refused(
        &self,
        host: &str,
        request: &Value,
        incident_id: Option<i64>,
        reason: &str,
    ) -> Value {
        let command = describe(request);
        if let Some(incident_id) = incident_id {
            let summary = format!("{command} on {host} refused: {reason}");
            self.step(db::Step {
                incident_id,
                kind: "approval",
                summary: &summary,
                host,
                target: request["unit"].as_str(),
                command: &command,
                approved_by: "decision-model",
                outcome: "denied",
            })
            .await;
        }
        json!({ "status": "refused", "host": host, "command": command, "reason": reason })
    }
}

#[derive(Deserialize, schemars::JsonSchema)]
struct CheckRequest {
    /// The host: lugh, nabu, nisaba, kuebiko, brigid, tenjin or odin.
    host: String,
    /// overview (uptime, failed units, disks, memory: start here), failed, status, show, cat (a unit's file), logs,
    /// errors (this boot's, or since), kernel, boots, timers, services, disk, mounts, memory, processes, network,
    /// gpu, sensors, system (NixOS generation), containers, container-logs, drives, smart, bcachefs.
    name: String,
    /// For status, show, cat and logs: a systemd unit, such as sonarr.service.
    unit: Option<String>,
    /// For logs, errors, kernel and container-logs: how many lines (default 200, at most 2000).
    lines: Option<u32>,
    /// For logs, errors and kernel: as journalctl takes it, such as "1 hour ago", "today" or "2026-12-16 03:00".
    since: Option<String>,
    /// For smart: a device name, such as sda or nvme0.
    device: Option<String>,
    /// For bcachefs: a mount point, such as /tank.
    mount: Option<String>,
    /// For container-logs: the container's name.
    container: Option<String>,
    /// The incident this is for, to record it there.
    incident_id: Option<i64>,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct ReadRequest {
    host: String,
    /// An absolute path under /etc or /var/lib (or the Nix store); a folder gives its listing. Secrets are refused
    /// and redacted.
    path: String,
    incident_id: Option<i64>,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct RunRequest {
    host: String,
    /// A read-only bash command, run as an unprivileged user that can read the journal, for up to a minute.
    command: String,
    /// Why it's needed: the decision model and the owner read this.
    why: String,
    incident_id: Option<i64>,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct FixRequest {
    host: String,
    /// restart (for a failed timer's job, its .service: runs it again) or reset-failed.
    action: String,
    /// The failed unit.
    unit: String,
    why: String,
    /// The incident it fixes; required, so every change to a host belongs to one.
    incident_id: i64,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct RootRequest {
    host: String,
    /// A bash command to run as root, for up to five minutes, once the owner approves.
    command: String,
    /// What it changes and why: the owner reads this to decide.
    why: String,
    incident_id: i64,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct ApprovalRequest {
    /// A request's number; none lists those waiting and those decided in the last day.
    id: Option<i64>,
    /// Seconds to wait for the owner's decision on a waiting request (at most 600).
    #[serde(default)]
    wait: u64,
}

#[tool_router]
impl Hosts {
    /// Run a named check on a host: unit status and logs, errors, disks, memory, processes, network, GPUs, SMART and
    /// so on. Always allowed.
    #[tool(annotations(
        read_only_hint = true,
        destructive_hint = false,
        idempotent_hint = true,
        open_world_hint = true
    ))]
    async fn check(&self, Parameters(req): Parameters<CheckRequest>) -> CallToolResult {
        or_error(
            async {
                let host = self.host(&req.host)?;
                let mut request = json!({ "op": "check", "name": req.name });
                let optional = [
                    ("unit", req.unit.map(Value::from)),
                    ("lines", req.lines.map(Value::from)),
                    ("since", req.since.map(Value::from)),
                    ("device", req.device.map(Value::from)),
                    ("mount", req.mount.map(Value::from)),
                    ("container", req.container.map(Value::from)),
                ];
                for (name, value) in optional {
                    if let Some(value) = value {
                        request[name] = value;
                    }
                }
                self.carry_out(
                    host,
                    "check",
                    &request,
                    None,
                    req.incident_id,
                    "allow-list",
                    None,
                )
                .await
            }
            .await,
        )
    }

    /// Read a file (or list a folder) under /etc or /var/lib on a host: configs and services' state. Secrets are
    /// refused or redacted. Always allowed.
    #[tool(annotations(
        read_only_hint = true,
        destructive_hint = false,
        idempotent_hint = true,
        open_world_hint = true
    ))]
    async fn read_file(&self, Parameters(req): Parameters<ReadRequest>) -> CallToolResult {
        or_error(
            async {
                let host = self.host(&req.host)?;
                let request = json!({ "op": "read", "path": req.path });
                self.carry_out(
                    host,
                    "read",
                    &request,
                    None,
                    req.incident_id,
                    "allow-list",
                    None,
                )
                .await
            }
            .await,
        )
    }

    /// Run any other read-only command on a host, as an unprivileged user. The decision model approves it, refuses
    /// it, or passes it to the owner (then the answer is a request number: see approval).
    #[tool(annotations(
        read_only_hint = true,
        destructive_hint = false,
        idempotent_hint = false,
        open_world_hint = true
    ))]
    async fn run_command(&self, Parameters(req): Parameters<RunRequest>) -> CallToolResult {
        or_error(
            async {
                let host = self.host(&req.host)?;
                let request = json!({ "op": "run", "command": req.command });
                let flag = format!(
                    "a read-only diagnostic command Hermes wants to run on {host} as an unprivileged user \
                     who can read the system journal. Its reason: {}",
                    req.why
                );
                let (verdict, said) = self.decide(&flag, &req.command).await;
                match verdict {
                    Verdict::Approve => {
                        self.carry_out(host, "run", &request, Some(&req.why), req.incident_id, "decision-model", None)
                            .await
                    }
                    Verdict::Deny => {
                        Ok(self.refused(host, &request, req.incident_id, "the decision model denied it").await)
                    }
                    Verdict::Escalate => {
                        let reason = format!("the decision model didn't approve it ({said})");
                        self.ask_owner(host, "run", &request, &req.why, req.incident_id, verdict.word(), &reason).await
                    }
                }
            }
            .await,
        )
    }

    /// Fix a failed unit: restart it (a timer's job: restart its .service to run it again) or clear its failed
    /// state. The decision model may approve this alone for ordinary services, twice per unit per day; otherwise
    /// the owner decides (the answer is then a request number: see approval).
    #[tool(annotations(
        read_only_hint = false,
        destructive_hint = false,
        idempotent_hint = false,
        open_world_hint = true
    ))]
    async fn fix_unit(&self, Parameters(req): Parameters<FixRequest>) -> CallToolResult {
        or_error(
            async {
                let host = self.host(&req.host)?;
                if !matches!(req.action.as_str(), "restart" | "reset-failed") {
                    bail!("action is restart or reset-failed; anything else is a root command for the owner");
                }
                let unit = policy::unit_name(&req.unit);
                let request = json!({ "op": "fix", "action": req.action, "unit": unit });
                let id = Some(req.incident_id);
                if let Some(reason) = policy::owner_only(&unit) {
                    return self.ask_owner(host, "fix", &request, &req.why, id, "not asked", reason).await;
                }
                let flag = format!(
                    "Hermes wants to {} the failed systemd unit {unit} on {host}. Its reason: {}",
                    if req.action == "restart" { "restart" } else { "clear the failed state of" },
                    req.why
                );
                let (verdict, said) = self.decide(&flag, &describe(&request)).await;
                match verdict {
                    Verdict::Deny => Ok(self.refused(host, &request, id, "the decision model denied it").await),
                    Verdict::Escalate => {
                        let reason = format!("the decision model didn't approve it ({said})");
                        self.ask_owner(host, "fix", &request, &req.why, id, verdict.word(), &reason).await
                    }
                    Verdict::Approve => {
                        let client = db::connect(&self.args.database).await?;
                        let done = db::solo_fixes(&client, host, &unit).await?;
                        if done >= policy::SOLO_PER_DAY {
                            let reason = format!(
                                "the decision model has fixed {unit} on {host} {done} times in the last day: a unit \
                                 that keeps failing needs the owner"
                            );
                            return self.ask_owner(host, "fix", &request, &req.why, id, verdict.word(), &reason).await;
                        }
                        let mut answer =
                            self.carry_out(host, "fix", &request, Some(&req.why), id, "decision-model", None).await?;
                        answer["report"] = json!(
                            "The decision model approved this alone: tell the owner what was done, on which host, \
                             and why."
                        );
                        Ok(answer)
                    }
                }
            }
            .await,
        )
    }

    /// Ask to run a command as root on a host: any change beyond fixing a failed unit. The decision model screens it
    /// and the owner approves it; the answer is a request number (see approval).
    #[tool(annotations(
        read_only_hint = false,
        destructive_hint = true,
        idempotent_hint = false,
        open_world_hint = true
    ))]
    async fn run_as_root(&self, Parameters(req): Parameters<RootRequest>) -> CallToolResult {
        or_error(
            async {
                let host = self.host(&req.host)?;
                let request = json!({ "op": "root", "command": req.command });
                let id = Some(req.incident_id);
                let flag = format!(
                    "a command Hermes wants to run as root on {host}; the owner approves it after you. Its \
                     reason: {}",
                    req.why
                );
                let (verdict, said) = self.decide(&flag, &req.command).await;
                if verdict == Verdict::Deny {
                    return Ok(self.refused(host, &request, id, "the decision model denied it").await);
                }
                let reason = format!("root commands always need the owner (decision model: {said})");
                self.ask_owner(host, "root", &request, &req.why, id, verdict.word(), &reason).await
            }
            .await,
        )
    }

    /// A request for the owner: its decision, and once approved, its result (the first call after approval runs
    /// it, once). Without an id: the requests waiting and those decided in the last day.
    #[tool(annotations(
        read_only_hint = false,
        destructive_hint = false,
        idempotent_hint = false,
        open_world_hint = true
    ))]
    async fn approval(&self, Parameters(req): Parameters<ApprovalRequest>) -> CallToolResult {
        or_error(
            async {
                let client = db::connect(&self.args.database).await?;
                db::expire(&client).await?;
                let Some(id) = req.id else {
                    return Ok(json!({ "requests": db::recent(&client).await? }));
                };
                let deadline = tokio::time::Instant::now() + Duration::from_secs(req.wait.min(600));
                let mut approval = loop {
                    let approval = db::get(&client, id)
                        .await?
                        .with_context(|| format!("no request #{id}"))?;
                    if approval["status"] != "pending" || tokio::time::Instant::now() >= deadline {
                        break approval;
                    }
                    tokio::time::sleep(Duration::from_secs(3)).await;
                    db::expire(&client).await?;
                };
                if approval["status"] == "approved" && db::take(&client, id).await? {
                    let host = approval["host"].as_str().unwrap_or_default().to_string();
                    let kind = approval["kind"].as_str().unwrap_or_default().to_string();
                    let request = approval["request"].clone();
                    let why = approval["why"].as_str().map(String::from);
                    let incident_id = approval["incident_id"].as_i64();
                    let result = match self
                        .carry_out(
                            &host,
                            &kind,
                            &request,
                            why.as_deref(),
                            incident_id,
                            "owner",
                            Some(id),
                        )
                        .await
                    {
                        Ok(answer) => answer,
                        Err(e) => json!({ "ok": false, "error": format!("{e:#}") }),
                    };
                    db::finish(&client, id, &result).await?;
                    approval["status"] = json!("done");
                    approval["result"] = result;
                }
                Ok(approval)
            }
            .await,
        )
    }
}

#[tool_handler(router = self.tool_router)]
impl ServerHandler for Hosts {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
            .with_server_info(Implementation::new("hosts", env!("CARGO_PKG_VERSION")))
            .with_instructions(
                "The homelab's hosts: lugh, nabu, nisaba, kuebiko, brigid, tenjin, odin (the desktops are often off). Look \
                 with check (start with overview) and read_file; they always run. run_command runs other read-only \
                 commands if the decision model approves. fix_unit restarts or resets a failed unit. run_as_root is \
                 for any other change, and always waits for the owner. A request that waits gets a number: tell the \
                 owner, then call approval with it. Pass incident_id so each step lands in the incident.",
            )
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    let mut client = db::connect(&args.database).await?;
    db::migrate(&mut client, args.reader.as_deref(), &args.approver).await?;
    drop(client);
    if args.migrate_only {
        return Ok(());
    }
    let http = reqwest::Client::builder().build()?;
    let hosts = Hosts {
        args: Arc::new(args),
        http,
        tool_router: Hosts::tool_router(),
    };
    hosts.serve(stdio()).await?.waiting().await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verdicts() {
        assert_eq!(verdict("APPROVE"), Verdict::Approve);
        assert_eq!(verdict(" deny.\n"), Verdict::Deny);
        assert_eq!(verdict("ESCALATE"), Verdict::Escalate);
        assert_eq!(verdict("I think APPROVE"), Verdict::Escalate);
        assert_eq!(verdict(""), Verdict::Escalate);
    }

    #[test]
    fn descriptions() {
        assert_eq!(
            describe(
                &json!({"op": "check", "name": "logs", "unit": "sonarr.service", "lines": 50})
            ),
            "check logs unit=sonarr.service lines=50"
        );
        assert_eq!(
            describe(&json!({"op": "fix", "action": "restart", "unit": "x.service"})),
            "systemctl restart x.service"
        );
        assert_eq!(
            describe(&json!({"op": "root", "command": "nix-collect-garbage -d"})),
            "nix-collect-garbage -d"
        );
    }
}
