//! The homelab agent's incident log, as an MCP server over stdio: each problem it looks into is an incident, with what
//! it saw, what it found, every step it took and who allowed each, and how it ended. The log is a PostgreSQL database
//! on lugh, which Grafana reads too. A closed incident's summary also goes into the shared memory service, so "this
//! happened before" turns up in recall without a search here.

mod db;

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

#[derive(Parser)]
struct Args {
    /// libpq connection string; peer authentication over the local socket.
    #[arg(long, default_value = "host=/run/postgresql dbname=incidents")]
    database: String,
    /// Roles that may read the log (Grafana's, the Telegram bridge's), granted at start when they exist.
    #[arg(long)]
    reader: Vec<String>,
    /// A role that may add steps to open incidents (the hosts tool's), granted at start when it exists.
    #[arg(long)]
    writer: Option<String>,
    /// The memory service's MCP endpoint, for closed incidents' summaries; none: they aren't remembered.
    #[arg(long)]
    memory: Option<String>,
    /// Only bring the schema up to date and grant the reader, then exit (the setup service at boot).
    #[arg(long)]
    migrate_only: bool,
}

fn ok(value: Value) -> CallToolResult {
    CallToolResult::structured(value)
}

fn or_error(result: Result<Value>) -> CallToolResult {
    result.map_or_else(|e| ok(json!({ "error": format!("{e:#}") })), ok)
}

/// One or two sentences for memory, from a closed incident.
fn memory_summary(incident: &Value) -> String {
    let field = |name: &str| incident[name].as_str().unwrap_or("").trim().to_string();
    let place = [field("host"), field("service")]
        .into_iter()
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    let date = field("opened_at").chars().take(10).collect::<String>();
    let mut text = format!(
        "Incident #{} ({date}{}): {}.",
        incident["id"],
        if place.is_empty() {
            String::new()
        } else {
            format!(", {place}")
        },
        field("title").trim_end_matches('.')
    );
    let diagnosis = field("diagnosis");
    if !diagnosis.is_empty() {
        text += &format!(" Cause: {}.", diagnosis.trim_end_matches('.'));
    }
    let resolution = field("resolution");
    if !resolution.is_empty() {
        text += &format!(
            " {}: {}.",
            if field("status") == "dismissed" {
                "Dismissed"
            } else {
                "Fixed by"
            },
            resolution.trim_end_matches('.')
        );
    }
    let pr = field("pr_url");
    if !pr.is_empty() {
        text += &format!(" ({pr})");
    }
    text
}

#[derive(Clone)]
struct Incidents {
    args: std::sync::Arc<Args>,
    http: reqwest::Client,
    tool_router: ToolRouter<Self>,
}

impl Incidents {
    async fn client(&self) -> Result<tokio_postgres::Client> {
        db::connect(&self.args.database).await
    }

    /// The summary of a closed incident into memory; the memory item's number.
    async fn remember(&self, incident: &Value) -> Result<Option<i64>> {
        let Some(url) = &self.args.memory else {
            return Ok(None);
        };
        let body = json!({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": { "name": "remember", "arguments": {
                "kind": "fact", "content": memory_summary(incident), "tags": ["incident"],
            }},
        });
        let reply: Value = self
            .http
            .post(url)
            .header("Accept", "application/json, text/event-stream")
            .json(&body)
            .send()
            .await
            .context("the memory service didn't answer")?
            .json()
            .await
            .context("the memory service's answer isn't JSON")?;
        if let Some(error) = reply.get("error") {
            bail!(
                "memory: {}",
                error["message"].as_str().unwrap_or(&error.to_string())
            );
        }
        let result = &reply["result"]["structuredContent"];
        if let Some(error) = result.get("error") {
            bail!("memory: {error}");
        }
        Ok(result["id"].as_i64())
    }
}

#[derive(Deserialize, schemars::JsonSchema)]
struct OpenRequest {
    /// A short title naming the problem, such as "sonarr keeps restarting on nisaba".
    title: String,
    /// What opened it: alert (from Alertmanager), daily-check, owner (the owner asked), or agent (noticed while working).
    source: String,
    /// info, warning (default) or critical.
    severity: Option<String>,
    /// The host it's on (lugh, nabu, nisaba, kuebiko, brigid, tenjin), if one.
    host: Option<String>,
    /// The service or unit, such as sonarr.service, if one.
    service: Option<String>,
    /// What was seen: the alert's text, the error, what the owner reported.
    #[serde(default)]
    symptom: String,
    /// For an alert, Alertmanager's fingerprint: if that alert already has an open incident, it's returned instead of
    /// a new one (existing: true).
    alert_fingerprint: Option<String>,
    /// The agent conversation working on it.
    conversation_id: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct UpdateRequest {
    id: i64,
    /// open, investigating, fixing, or waiting (on the owner). Close with close_incident.
    status: Option<String>,
    severity: Option<String>,
    title: Option<String>,
    host: Option<String>,
    service: Option<String>,
    /// What was seen, rewritten whole if more is known.
    symptom: Option<String>,
    /// The cause as now understood, rewritten whole as it becomes clearer.
    diagnosis: Option<String>,
    /// The pull request with the fix.
    pr_url: Option<String>,
    conversation_id: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct StepRequest {
    incident_id: i64,
    /// observation (something found), command (a read-only check run), action (a change made on a host), approval (an
    /// approval asked for or given), or note.
    kind: String,
    /// One or two sentences: what was done or found, and what it showed.
    summary: String,
    host: Option<String>,
    /// What an action acted on, such as a systemd unit name. Required for actions.
    target: Option<String>,
    /// The exact command, for commands and actions.
    command: Option<String>,
    /// For commands and actions: allow-list, decision-model, owner, or none.
    approved_by: Option<String>,
    /// ok, failed, denied, or pending.
    outcome: Option<String>,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct CloseRequest {
    id: i64,
    /// resolved (fixed, or gone with a known cause) or dismissed (a false alarm, or nothing to do).
    status: String,
    /// How it ended: what fixed it, or why there was nothing to do. One or two sentences.
    resolution: String,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct GetRequest {
    id: i64,
}

fn default_status() -> String {
    "open".into()
}
fn default_days() -> i32 {
    30
}
fn default_limit() -> i64 {
    20
}

#[derive(Deserialize, schemars::JsonSchema)]
struct ListRequest {
    /// open (default: every incident not closed), closed, any, or one status.
    #[serde(default = "default_status")]
    status: String,
    host: Option<String>,
    service: Option<String>,
    /// Opened within this many days (default 30).
    #[serde(default = "default_days")]
    days: i32,
    #[serde(default = "default_limit")]
    limit: i64,
}

#[derive(Deserialize, schemars::JsonSchema)]
struct SearchRequest {
    /// Words to find in past incidents, as in a web search: `nisaba disk`, `"out of memory" -nabu`.
    query: String,
    #[serde(default = "default_limit")]
    limit: i64,
}

#[tool_router]
impl Incidents {
    /// Open an incident for a problem being looked into, before investigating. An alert that already has an open
    /// incident gets that one back.
    #[tool(annotations(
        read_only_hint = false,
        destructive_hint = false,
        idempotent_hint = false,
        open_world_hint = false
    ))]
    async fn open_incident(&self, Parameters(req): Parameters<OpenRequest>) -> CallToolResult {
        or_error(
            async {
                db::one_of("source", &req.source, db::SOURCES)?;
                let severity = req.severity.as_deref().unwrap_or("warning");
                db::one_of("severity", severity, db::SEVERITIES)?;
                let new = db::NewIncident {
                    title: &req.title,
                    source: &req.source,
                    severity,
                    host: req.host.as_deref(),
                    service: req.service.as_deref(),
                    symptom: &req.symptom,
                    alert_fingerprint: req.alert_fingerprint.as_deref(),
                    conversation_id: req.conversation_id.as_deref(),
                };
                db::open(&self.client().await?, &new).await
            }
            .await,
        )
    }

    /// Change an open incident: its status as work goes on, the diagnosis as it becomes clear, the pull request.
    #[tool(annotations(
        read_only_hint = false,
        destructive_hint = false,
        idempotent_hint = true,
        open_world_hint = false
    ))]
    async fn update_incident(&self, Parameters(req): Parameters<UpdateRequest>) -> CallToolResult {
        or_error(
            async {
                if let Some(status) = &req.status {
                    if db::CLOSED.contains(&status.as_str()) {
                        bail!("close an incident with close_incident, which records how it ended");
                    }
                    db::one_of("status", status, db::STATUSES)?;
                }
                if let Some(severity) = &req.severity {
                    db::one_of("severity", severity, db::SEVERITIES)?;
                }
                let fields = [
                    ("status", req.status.as_deref()),
                    ("severity", req.severity.as_deref()),
                    ("title", req.title.as_deref()),
                    ("host", req.host.as_deref()),
                    ("service", req.service.as_deref()),
                    ("symptom", req.symptom.as_deref()),
                    ("diagnosis", req.diagnosis.as_deref()),
                    ("pr_url", req.pr_url.as_deref()),
                    ("conversation_id", req.conversation_id.as_deref()),
                ];
                db::update(&self.client().await?, req.id, &fields).await
            }
            .await,
        )
    }

    /// Record a step on an open incident: something found, a command run, an action taken, an approval. Record every
    /// command and action, with who approved it.
    #[tool(annotations(
        read_only_hint = false,
        destructive_hint = false,
        idempotent_hint = false,
        open_world_hint = false
    ))]
    async fn add_step(&self, Parameters(req): Parameters<StepRequest>) -> CallToolResult {
        or_error(
            async {
                db::one_of("kind", &req.kind, db::KINDS)?;
                if let Some(approver) = &req.approved_by {
                    db::one_of("approved_by", approver, db::APPROVERS)?;
                }
                if let Some(outcome) = &req.outcome {
                    db::one_of("outcome", outcome, db::OUTCOMES)?;
                }
                if req.kind == "action" && (req.host.is_none() || req.target.is_none()) {
                    bail!("an action needs its host and target");
                }
                let step = db::NewStep {
                    incident_id: req.incident_id,
                    kind: &req.kind,
                    summary: &req.summary,
                    host: req.host.as_deref(),
                    target: req.target.as_deref(),
                    command: req.command.as_deref(),
                    approved_by: req.approved_by.as_deref(),
                    outcome: req.outcome.as_deref(),
                };
                db::add_step(&self.client().await?, &step).await
            }
            .await,
        )
    }

    /// Close an incident: resolved or dismissed, with how it ended. Its summary goes into memory.
    #[tool(annotations(
        read_only_hint = false,
        destructive_hint = false,
        idempotent_hint = false,
        open_world_hint = false
    ))]
    async fn close_incident(&self, Parameters(req): Parameters<CloseRequest>) -> CallToolResult {
        or_error(
            async {
                db::one_of("status", &req.status, db::CLOSED)?;
                if req.resolution.trim().is_empty() {
                    bail!("say how it ended in resolution");
                }
                let client = self.client().await?;
                let mut incident = db::close(&client, req.id, &req.status, &req.resolution).await?;
                match self.remember(&incident).await {
                    Ok(Some(memory_id)) => {
                        db::set_memory(&client, req.id, memory_id).await?;
                        incident["memory_id"] = json!(memory_id);
                    }
                    Ok(None) => {}
                    // Closed either way; memory is a convenience.
                    Err(e) => incident["memory_error"] = json!(format!("{e:#}")),
                }
                Ok(incident)
            }
            .await,
        )
    }

    /// One incident with all its steps.
    #[tool(annotations(
        read_only_hint = true,
        destructive_hint = false,
        idempotent_hint = true,
        open_world_hint = false
    ))]
    async fn get_incident(&self, Parameters(req): Parameters<GetRequest>) -> CallToolResult {
        or_error(async { db::get(&self.client().await?, req.id).await }.await)
    }

    /// Incidents, newest first: by default the ones still open.
    #[tool(annotations(
        read_only_hint = true,
        destructive_hint = false,
        idempotent_hint = true,
        open_world_hint = false
    ))]
    async fn list_incidents(&self, Parameters(req): Parameters<ListRequest>) -> CallToolResult {
        or_error(
            async {
                let filter = db::ListFilter {
                    status: &req.status,
                    host: req.host.as_deref(),
                    service: req.service.as_deref(),
                    days: req.days.clamp(1, 3650),
                    limit: req.limit.clamp(1, 200),
                };
                db::list(&self.client().await?, &filter).await
            }
            .await,
        )
    }

    /// Search past incidents by words, best match first: has this happened before, and what fixed it?
    #[tool(annotations(
        read_only_hint = true,
        destructive_hint = false,
        idempotent_hint = true,
        open_world_hint = false
    ))]
    async fn search_incidents(&self, Parameters(req): Parameters<SearchRequest>) -> CallToolResult {
        or_error(
            async { db::search(&self.client().await?, &req.query, req.limit.clamp(1, 50)).await }
                .await,
        )
    }
}

#[tool_handler(router = self.tool_router)]
impl ServerHandler for Incidents {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
            .with_server_info(Implementation::new("incidents", env!("CARGO_PKG_VERSION")))
            .with_instructions(
                "The homelab's incident log. Open an incident before investigating a problem (an alert opens one \
                 per fingerprint), record each finding, command and action with add_step (who approved it, how it \
                 went), keep status and diagnosis current with update_incident, and close it with how it ended. \
                 search_incidents finds past ones: look there first, it may have happened before.",
            )
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    let mut client = db::connect(&args.database).await?;
    db::migrate(&mut client, &args.reader, args.writer.as_deref()).await?;
    drop(client);
    if args.migrate_only {
        return Ok(());
    }
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()?;
    let incidents = Incidents {
        args: std::sync::Arc::new(args),
        http,
        tool_router: Incidents::tool_router(),
    };
    incidents.serve(stdio()).await?.waiting().await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn summary_names_place_cause_fix_and_pr() {
        let incident = json!({
            "id": 12, "opened_at": "2026-12-16T07:00:00Z", "status": "resolved", "host": "nisaba",
            "service": "sonarr.service", "title": "Sonarr kept restarting.", "diagnosis": "its database was locked",
            "resolution": "restarted it after the backup finished", "pr_url": "https://git.example/pr/3",
        });
        assert_eq!(
            memory_summary(&incident),
            "Incident #12 (2026-12-16, nisaba sonarr.service): Sonarr kept restarting. Cause: its database was \
             locked. Fixed by: restarted it after the backup finished. (https://git.example/pr/3)"
        );
    }

    #[test]
    fn summary_of_a_dismissed_incident_without_place() {
        let incident = json!({
            "id": 3, "opened_at": "2026-12-16T07:00:00Z", "status": "dismissed", "title": "Disk alert",
            "resolution": "a test alert",
        });
        assert_eq!(
            memory_summary(&incident),
            "Incident #3 (2026-12-16): Disk alert. Dismissed: a test alert."
        );
    }

    #[test]
    fn closing_statuses_are_refused_by_update() {
        assert!(db::one_of("status", "resolved", db::STATUSES).is_ok());
        assert!(db::CLOSED.contains(&"resolved"));
        assert!(db::one_of("status", "done", db::STATUSES).is_err());
    }
}
