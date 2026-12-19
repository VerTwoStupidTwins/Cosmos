//! The homelab agent's Telegram bridge, run as its own user (pi-telegram), the only holder of the bot's token. It
//! works in the owner's group, which has topics:
//!
//! - Each incident gets a topic of its own, opened when the incident is (the bridge watches the incident log): what
//!   was seen, the agent's messages about it, the approvals it needs, the owner's replies, and, once it closes, how
//!   it ended, with the topic marked and closed.
//! - Approvals outside any incident go to the approvals topic; the agent's other messages to the general topic.
//! - It watches the hosts tool's approvals itself and posts each new request with Approve and Deny buttons. A press
//!   calls decide() as this bridge's own database login, which the agent (pi) can't use, so the agent can neither
//!   press a button nor answer for the owner. The message is then rewritten with the outcome, however the request was
//!   answered (here, pi-approve, or a day's silence), so no stale buttons are left.
//! - Only the owner's account counts: anyone else's messages and presses are ignored.
//! - The agent writes through a socket the bridge listens on (systemd passes it in; only pi may write to it), and the
//!   owner's messages go to the agent's own socket, tagged with their incident when written in its topic.
//!
//! The Bot API is used directly, by long polling: nothing listens on the internet.

use std::collections::BTreeMap;
use std::os::fd::FromRawFd;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use clap::Parser;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::Mutex;
use tokio_postgres::{Client, NoTls};

#[derive(Parser)]
struct Args {
    /// The bot's token.
    #[arg(long)]
    token_file: PathBuf,
    /// The owner's Telegram account ID.
    #[arg(long)]
    owner_file: PathBuf,
    /// Where to talk, as JSON: {"chat": the owner's group's ID}. The bridge makes its topics there itself.
    #[arg(long)]
    chat_file: PathBuf,
    /// The hosts tool's database, as this bridge's login (an approver there).
    #[arg(long, default_value = "host=/run/postgresql dbname=pi_hosts")]
    database: String,
    /// The incident log, read-only.
    #[arg(long, default_value = "host=/run/postgresql dbname=incidents")]
    incidents: String,
    /// Where the bridge keeps its place in Telegram's updates, the messages it sent for requests, and the incidents'
    /// topics.
    #[arg(long, default_value = "/var/lib/pi-telegram/state.json")]
    state: PathBuf,
    /// The agent's socket for the owner's messages.
    #[arg(long, default_value = "/run/pi-agent/inbox.sock")]
    agent_socket: PathBuf,
    /// How often to look for new requests and incidents.
    #[arg(long, default_value_t = 5)]
    poll_seconds: u64,
}

#[derive(Deserialize)]
struct Chat {
    chat: i64,
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Debug)]
struct Topic {
    thread: i64,
    closed: bool,
}

#[derive(Serialize, Deserialize, Default)]
struct State {
    /// The next Telegram update to ask for.
    offset: i64,
    /// Requests announced and not yet settled: request number to message.
    announced: BTreeMap<i64, i64>,
    /// Each incident's topic.
    #[serde(default)]
    topics: BTreeMap<i64, Topic>,
    /// Incidents up to here are known: older ones never get a topic (those before the bridge, or closed unseen).
    #[serde(default)]
    seen_incident: i64,
    /// The topics the bridge made for itself at its first start: requests outside incidents, and the rest.
    #[serde(default)]
    approvals_topic: Option<i64>,
    #[serde(default)]
    general_topic: Option<i64>,
}

/// The topics the bridge makes for itself, with their names.
const APPROVALS: &str = "Approvals";
const GENERAL: &str = "Hermes";

struct Bridge {
    args: Args,
    http: reqwest::Client,
    api: String,
    owner: i64,
    chat: Chat,
    state: Mutex<State>,
}

/// A request as the owner reads it.
struct Request {
    id: i64,
    host: String,
    kind: String,
    command: String,
    why: String,
    decision: Option<String>,
    incident_id: Option<i64>,
    status: String,
    decided_by: Option<String>,
}

const REQUESTS: &str = "SELECT id, host, kind, command, why, decision, incident_id, status, decided_by \
     FROM approvals";

fn request(row: &tokio_postgres::Row) -> Request {
    Request {
        id: row.get(0),
        host: row.get(1),
        kind: row.get(2),
        command: row.get(3),
        why: row.get(4),
        decision: row.get(5),
        incident_id: row.get(6),
        status: row.get(7),
        decided_by: row.get(8),
    }
}

/// An incident as its topic shows it.
struct Incident {
    id: i64,
    title: String,
    status: String,
    severity: String,
    host: Option<String>,
    service: Option<String>,
    symptom: String,
    resolution: Option<String>,
    pr_url: Option<String>,
}

const INCIDENTS: &str =
    "SELECT id, title, status, severity, host, service, symptom, resolution, pr_url FROM incidents";

fn incident(row: &tokio_postgres::Row) -> Incident {
    Incident {
        id: row.get(0),
        title: row.get(1),
        status: row.get(2),
        severity: row.get(3),
        host: row.get(4),
        service: row.get(5),
        symptom: row.get(6),
        resolution: row.get(7),
        pr_url: row.get(8),
    }
}

fn kind_name(kind: &str) -> &str {
    match kind {
        "run" => "command",
        "fix" => "fix a failed unit",
        "root" => "root command",
        other => other,
    }
}

fn request_body(r: &Request) -> String {
    let mut text = format!(
        "{} · {}\n\n{}\n\nWhy: {}",
        r.host,
        kind_name(&r.kind),
        r.command,
        r.why
    );
    let mut notes = Vec::new();
    if let Some(d) = r.decision.as_deref().filter(|d| *d != "not asked") {
        notes.push(format!("Decision model: {d}"));
    }
    if let Some(i) = r.incident_id {
        notes.push(format!("Incident #{i}"));
    }
    if !notes.is_empty() {
        text += &format!("\n{}", notes.join(" · "));
    }
    text
}

/// The request's message: what, where, why, and what the decision model said.
fn describe(r: &Request) -> String {
    format!("Request #{} waiting for you\n{}", r.id, request_body(r))
}

/// The same once settled, without buttons.
fn settled(r: &Request) -> String {
    // No time: the database's would be UTC, the owner's time zone isn't in the repository, and the press is the
    // moment of the decision anyway.
    let by = match r.decided_by.as_deref() {
        Some("pi-telegram") => " here".to_string(),
        Some(user) => format!(" with pi-approve ({user})"),
        None => String::new(),
    };
    let outcome = match r.status.as_str() {
        "approved" | "running" | "done" => format!("✅ Approved{by}"),
        "denied" => format!("❌ Denied{by}"),
        "expired" => "⌛ Expired: nobody answered within a day".to_string(),
        other => other.to_string(),
    };
    format!("Request #{}\n{}\n\n{outcome}", r.id, request_body(r))
}

/// A topic's name: Telegram allows 128 characters.
fn topic_name(i: &Incident, mark: &str) -> String {
    let name = format!("{mark}#{} {}", i.id, i.title);
    name.chars().take(128).collect()
}

fn opening(i: &Incident) -> String {
    let place = [i.host.as_deref(), i.service.as_deref()]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join(" · ");
    let mut text = format!("Incident #{} opened ({})", i.id, i.severity);
    if !place.is_empty() {
        text += &format!("\n{place}");
    }
    text += &format!("\n\n{}", i.title);
    if !i.symptom.trim().is_empty() {
        text += &format!("\n\nSeen: {}", i.symptom.trim());
    }
    text
}

fn closing(i: &Incident) -> (String, &'static str) {
    let (word, mark) = if i.status == "resolved" {
        ("Resolved", "✅ ")
    } else {
        ("Dismissed", "✖ ")
    };
    let mut text = format!(
        "{mark}{word}: {}",
        i.resolution.as_deref().unwrap_or("").trim()
    );
    if let Some(pr) = &i.pr_url {
        text += &format!("\n{pr}");
    }
    (text, mark)
}

fn buttons(id: i64) -> Value {
    json!({ "inline_keyboard": [[
        { "text": "✅ Approve", "callback_data": format!("approve:{id}") },
        { "text": "❌ Deny", "callback_data": format!("deny:{id}") },
    ]]})
}

/// Telegram's limit is 4096 characters a message.
fn chunks(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut current = String::new();
    for line in text.split_inclusive('\n') {
        if current.chars().count() + line.chars().count() > 4000 && !current.is_empty() {
            out.push(std::mem::take(&mut current));
        }
        current.push_str(line);
        while current.chars().count() > 4000 {
            let cut: String = current.chars().take(4000).collect();
            current = current.chars().skip(4000).collect();
            out.push(cut);
        }
    }
    if !current.is_empty() {
        out.push(current);
    }
    out
}

/// What the owner wrote, for the agent: in an incident's topic, tagged with the incident.
fn for_agent(text: &str, thread: Option<i64>, topics: &BTreeMap<i64, Topic>) -> Value {
    let incident = thread.and_then(|t| {
        topics
            .iter()
            .find(|(_, topic)| topic.thread == t)
            .map(|(id, _)| *id)
    });
    match incident {
        Some(id) => json!({ "text": text, "incident": id }),
        None => json!({ "text": text }),
    }
}

impl Bridge {
    async fn call(&self, method: &str, body: Value) -> Result<Value> {
        let reply: Value = self
            .http
            .post(format!("{}/{method}", self.api))
            .json(&body)
            .timeout(Duration::from_secs(70))
            .send()
            .await
            .with_context(|| format!("Telegram {method}"))?
            .json()
            .await?;
        if reply["ok"] != true {
            bail!(
                "Telegram {method}: {}",
                reply["description"].as_str().unwrap_or("failed")
            );
        }
        Ok(reply["result"].clone())
    }

    /// A message into a topic (none: the group's General).
    async fn post(&self, thread: Option<i64>, text: &str, markup: Option<Value>) -> Result<i64> {
        let mut last = 0;
        let parts = chunks(text);
        let count = parts.len();
        for (n, part) in parts.into_iter().enumerate() {
            let mut body = json!({ "chat_id": self.chat.chat, "text": part });
            if let Some(thread) = thread {
                body["message_thread_id"] = json!(thread);
            }
            if n + 1 == count
                && let Some(markup) = &markup
            {
                body["reply_markup"] = markup.clone();
            }
            last = self.call("sendMessage", body).await?["message_id"]
                .as_i64()
                .unwrap_or(0);
        }
        Ok(last)
    }

    async fn connect(dsn: &str) -> Result<Client> {
        let (client, connection) = tokio_postgres::connect(dsn, NoTls).await?;
        tokio::spawn(async move {
            if let Err(e) = connection.await {
                eprintln!("database connection: {e}");
            }
        });
        Ok(client)
    }

    async fn save(&self, state: &State) -> Result<()> {
        let tmp = self.args.state.with_extension("tmp");
        tokio::fs::write(&tmp, serde_json::to_vec(state)?).await?;
        tokio::fs::rename(&tmp, &self.args.state).await?;
        Ok(())
    }

    /// A topic for each new incident; closed incidents' topics told how it ended, marked and closed.
    async fn sync_incidents(&self, state: &mut State) -> Result<bool> {
        let db = Self::connect(&self.args.incidents).await?;
        let mut changed = false;
        if state.seen_incident == 0 {
            // First start: only incidents from now on get topics.
            state.seen_incident = db
                .query_one("SELECT coalesce(max(id), 0) FROM incidents", &[])
                .await?
                .get(0);
            return Ok(true);
        }
        for row in db
            .query(
                &format!("{INCIDENTS} WHERE id > $1 AND closed_at IS NULL ORDER BY id"),
                &[&state.seen_incident],
            )
            .await?
        {
            let i = incident(&row);
            let topic = self.call(
                "createForumTopic",
                json!({ "chat_id": self.chat.chat, "name": topic_name(&i, "") }),
            );
            let thread = topic.await?["message_thread_id"]
                .as_i64()
                .context("no topic made")?;
            state.topics.insert(
                i.id,
                Topic {
                    thread,
                    closed: false,
                },
            );
            self.post(Some(thread), &opening(&i), None).await?;
            changed = true;
        }
        let newest: Option<i64> = db
            .query_one("SELECT max(id) FROM incidents", &[])
            .await?
            .get(0);
        if let Some(newest) = newest.filter(|n| *n > state.seen_incident) {
            state.seen_incident = newest;
            changed = true;
        }
        let open: Vec<(i64, Topic)> = state
            .topics
            .iter()
            .filter(|(_, t)| !t.closed)
            .map(|(i, t)| (*i, *t))
            .collect();
        for (id, topic) in open {
            let Some(row) = db
                .query_opt(
                    &format!("{INCIDENTS} WHERE id = $1 AND closed_at IS NOT NULL"),
                    &[&id],
                )
                .await?
            else {
                continue;
            };
            let i = incident(&row);
            let (text, mark) = closing(&i);
            self.post(Some(topic.thread), &text, None).await?;
            let name = json!({ "chat_id": self.chat.chat, "message_thread_id": topic.thread, "name": topic_name(&i, mark) });
            if let Err(e) = self.call("editForumTopic", name).await {
                eprintln!("renaming incident #{id}'s topic: {e:#}");
            }
            let close = json!({ "chat_id": self.chat.chat, "message_thread_id": topic.thread });
            if let Err(e) = self.call("closeForumTopic", close).await {
                eprintln!("closing incident #{id}'s topic: {e:#}");
            }
            state.topics.insert(
                id,
                Topic {
                    thread: topic.thread,
                    closed: true,
                },
            );
            changed = true;
        }
        Ok(changed)
    }

    /// Where a request goes: its incident's topic, or the approvals topic.
    fn request_thread(&self, state: &State, r: &Request) -> Option<i64> {
        r.incident_id
            .and_then(|i| state.topics.get(&i))
            .map(|t| t.thread)
            .or(state.approvals_topic)
    }

    /// Its own topics, made at the first start (a topic deleted by hand is made again after a restart, once the
    /// state file forgets it).
    async fn ensure_topics(&self) -> Result<()> {
        let mut state = self.state.lock().await;
        let mut changed = false;
        let fields = &mut *state;
        for (name, slot) in [
            (APPROVALS, &mut fields.approvals_topic),
            (GENERAL, &mut fields.general_topic),
        ] {
            if slot.is_none() {
                let made = self
                    .call(
                        "createForumTopic",
                        json!({ "chat_id": self.chat.chat, "name": name }),
                    )
                    .await?;
                *slot = Some(
                    made["message_thread_id"]
                        .as_i64()
                        .context("no topic made")?,
                );
                changed = true;
            }
        }
        if changed {
            let general = state.general_topic;
            self.save(&state).await?;
            drop(state);
            self.post(general, "Hermes here: incidents get topics of their own, requests outside them go to Approvals, and the rest is here.", None).await?;
        }
        Ok(())
    }

    /// New requests out, settled ones rewritten.
    async fn sync_requests(&self, state: &mut State) -> Result<bool> {
        let db = Self::connect(&self.args.database).await?;
        let mut changed = false;
        let pending = db
            .query(
                &format!("{REQUESTS} WHERE status = 'pending' AND asked_at > now() - interval '24 hours' ORDER BY id"),
                &[],
            )
            .await?;
        for row in &pending {
            let r = request(row);
            if state.announced.contains_key(&r.id) {
                continue;
            }
            let thread = self.request_thread(state, &r);
            let message = self
                .post(thread, &describe(&r), Some(buttons(r.id)))
                .await?;
            state.announced.insert(r.id, message);
            changed = true;
        }
        let waiting: Vec<i64> = pending.iter().map(|row| row.get::<_, i64>(0)).collect();
        let settled_ids: Vec<i64> = state
            .announced
            .keys()
            .copied()
            .filter(|id| !waiting.contains(id))
            .collect();
        for id in settled_ids {
            let message = state.announced[&id];
            if let Some(row) = db
                .query_opt(&format!("{REQUESTS} WHERE id = $1"), &[&id])
                .await?
            {
                let mut r = request(&row);
                if r.status == "pending" {
                    // Over a day old: the hosts tool marks it expired when next asked.
                    r.status = "expired".into();
                }
                self.edit(message, &settled(&r)).await;
            }
            state.announced.remove(&id);
            changed = true;
        }
        Ok(changed)
    }

    async fn sync(&self) -> Result<()> {
        let mut state = self.state.lock().await;
        // Incidents first, so a request made with its incident finds the incident's topic.
        let incidents = self.sync_incidents(&mut state).await;
        let requests = self.sync_requests(&mut state).await;
        if *incidents.as_ref().unwrap_or(&true) || *requests.as_ref().unwrap_or(&true) {
            self.save(&state).await?;
        }
        incidents?;
        requests?;
        Ok(())
    }

    async fn edit(&self, message: i64, text: &str) {
        let body = json!({ "chat_id": self.chat.chat, "message_id": message, "text": text });
        if let Err(e) = self.call("editMessageText", body).await {
            eprintln!("editing message {message}: {e:#}");
        }
    }

    /// A button press: the owner's decision, through decide().
    async fn pressed(&self, query: &Value) -> Result<()> {
        let id = query["id"].as_str().unwrap_or_default().to_string();
        let from = query["from"]["id"].as_i64().unwrap_or(0);
        let answer = async |text: &str| {
            let _ = self
                .call(
                    "answerCallbackQuery",
                    json!({ "callback_query_id": id, "text": text }),
                )
                .await;
        };
        if from != self.owner || query["message"]["chat"]["id"].as_i64() != Some(self.chat.chat) {
            eprintln!("ignored a button press from account {from}");
            answer("Only the owner can answer requests.").await;
            return Ok(());
        }
        let data = query["data"].as_str().unwrap_or_default();
        let Some((choice, number)) = data.split_once(':') else {
            return Ok(());
        };
        let Ok(number) = number.parse::<i64>() else {
            return Ok(());
        };
        let approve = choice == "approve";
        let db = Self::connect(&self.args.database).await?;
        let said: String = db
            .query_one("SELECT decide($1, $2)", &[&number, &approve])
            .await?
            .get(0);
        eprintln!(
            "owner {}: {said}",
            if approve { "approved" } else { "denied" }
        );
        answer(&said.chars().take(190).collect::<String>()).await;
        self.sync().await
    }

    /// A message from the owner in the group: to the agent, if it is listening.
    async fn message(&self, message: &Value) -> Result<()> {
        let from = message["from"]["id"].as_i64().unwrap_or(0);
        // In a group, Telegram passes the bot its own posts too (topic openings and the like): nothing to report.
        if message["from"]["is_bot"] == true
            && message["chat"]["id"].as_i64() == Some(self.chat.chat)
        {
            return Ok(());
        }
        if from != self.owner || message["chat"]["id"].as_i64() != Some(self.chat.chat) {
            eprintln!(
                "ignored a message from account {from} in chat {}",
                message["chat"]["id"]
            );
            return Ok(());
        }
        // Topic housekeeping (a topic made, renamed, closed) arrives as messages without text.
        let Some(text) = message["text"].as_str() else {
            return Ok(());
        };
        let thread = message["message_thread_id"]
            .as_i64()
            .filter(|_| message["is_topic_message"] == true);
        if thread.is_some() && thread == self.state.lock().await.approvals_topic {
            return Ok(());
        }
        let mut line = {
            let state = self.state.lock().await;
            for_agent(text, thread, &state.topics)
        };
        // So a message Telegram delivers twice is taken once.
        line["message_id"] = message["message_id"].clone();
        let Ok(mut agent) = UnixStream::connect(&self.args.agent_socket).await else {
            let note = "The agent isn't running. Approvals still work here; for anything else, use pi-lugh.";
            self.post(thread, note, None).await?;
            return Ok(());
        };
        let delivered = async {
            agent.write_all(format!("{line}\n").as_bytes()).await?;
            agent.shutdown().await?;
            let mut reply = String::new();
            agent.read_to_string(&mut reply).await?;
            let reply: Value = serde_json::from_str(reply.trim()).context("no answer")?;
            if reply["ok"] != true {
                bail!("{}", reply["error"].as_str().unwrap_or("refused"));
            }
            anyhow::Ok(())
        }
        .await;
        if let Err(e) = delivered {
            eprintln!("the agent didn't take a message: {e:#}");
            self.post(
                thread,
                &format!("The agent couldn't take that: {e:#}"),
                None,
            )
            .await?;
        }
        Ok(())
    }

    async fn poll_updates(self: Arc<Self>) {
        loop {
            let offset = self.state.lock().await.offset;
            let body = json!({ "offset": offset, "timeout": 50, "allowed_updates": ["message", "callback_query"] });
            let updates = match self.call("getUpdates", body).await {
                Ok(u) => u,
                Err(e) => {
                    eprintln!("{e:#}");
                    tokio::time::sleep(Duration::from_secs(10)).await;
                    continue;
                }
            };
            for update in updates.as_array().into_iter().flatten() {
                let result = if let Some(query) = update.get("callback_query") {
                    self.pressed(query).await
                } else if let Some(message) = update.get("message") {
                    self.message(message).await
                } else {
                    Ok(())
                };
                if let Err(e) = result {
                    eprintln!("update {}: {e:#}", update["update_id"]);
                }
                let mut state = self.state.lock().await;
                state.offset = update["update_id"].as_i64().unwrap_or(0) + 1;
                if let Err(e) = self.save(&state).await {
                    eprintln!("saving state: {e:#}");
                }
            }
        }
    }

    async fn watch(self: Arc<Self>) {
        loop {
            if let Err(e) = self.sync().await {
                eprintln!("{e:#}");
            }
            tokio::time::sleep(Duration::from_secs(self.args.poll_seconds)).await;
        }
    }

    /// The agent's messages: one JSON object per connection, {"text": ..., "incident": N (optional)}.
    async fn outbox(self: Arc<Self>, listener: UnixListener) {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                continue;
            };
            let bridge = self.clone();
            tokio::spawn(async move {
                let mut raw = Vec::new();
                let reply = match (&mut stream).take(256 * 1024).read_to_end(&mut raw).await {
                    Err(e) => json!({ "ok": false, "error": e.to_string() }),
                    Ok(_) => bridge
                        .from_agent(&raw)
                        .await
                        .unwrap_or_else(|e| json!({ "ok": false, "error": format!("{e:#}") })),
                };
                let _ = stream.write_all(format!("{reply}\n").as_bytes()).await;
            });
        }
    }

    async fn from_agent(&self, raw: &[u8]) -> Result<Value> {
        let v: Value =
            serde_json::from_slice(raw).context("send {\"text\": ..., \"incident\": N}")?;
        let text = v["text"].as_str().context("no text")?;
        let thread = match v["incident"].as_i64() {
            Some(id) => {
                // A message about an incident opened a moment ago: its topic may not be made yet.
                if !self.state.lock().await.topics.contains_key(&id) {
                    self.sync().await?;
                }
                let state = self.state.lock().await;
                Some(
                    state
                        .topics
                        .get(&id)
                        .map(|t| t.thread)
                        .with_context(|| format!("incident #{id} has no topic"))?,
                )
            }
            None => self.state.lock().await.general_topic,
        };
        let id = self.post(thread, text, None).await?;
        Ok(json!({ "ok": true, "message_id": id }))
    }
}

/// The socket systemd opened for the agent (pi-telegram.socket), as fd 3.
fn passed_socket() -> Result<UnixListener> {
    if std::env::var("LISTEN_FDS").ok().as_deref() != Some("1") {
        bail!("expects one socket from systemd (LISTEN_FDS=1)");
    }
    // SAFETY: systemd passes the listening socket as fd 3, and nothing else owns it.
    let listener = unsafe { std::os::unix::net::UnixListener::from_raw_fd(3) };
    listener.set_nonblocking(true)?;
    Ok(UnixListener::from_std(listener)?)
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    let token = std::fs::read_to_string(&args.token_file)
        .context("the token")?
        .trim()
        .to_string();
    let owner = std::fs::read_to_string(&args.owner_file)
        .context("the owner")?
        .trim()
        .parse()
        .context("the owner's account ID")?;
    let chat: Chat =
        serde_json::from_str(&std::fs::read_to_string(&args.chat_file).context("the chat")?)
            .context("the chat file")?;
    let state = match std::fs::read(&args.state) {
        Ok(raw) => serde_json::from_slice(&raw).unwrap_or_default(),
        Err(_) => State::default(),
    };
    let listener = passed_socket()?;
    let bridge = Arc::new(Bridge {
        api: format!("https://api.telegram.org/bot{token}"),
        http: reqwest::Client::builder().build()?,
        owner,
        chat,
        state: Mutex::new(state),
        args,
    });
    bridge
        .ensure_topics()
        .await
        .context("making its topics (is the bot an admin that may manage topics?)")?;
    eprintln!("started");
    tokio::join!(
        bridge.clone().poll_updates(),
        bridge.clone().watch(),
        bridge.clone().outbox(listener)
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn r(status: &str, by: Option<&str>) -> Request {
        Request {
            id: 7,
            host: "nisaba".into(),
            kind: "root".into(),
            command: "nix-collect-garbage -d".into(),
            why: "the disk is full".into(),
            decision: Some("APPROVE".into()),
            incident_id: Some(3),
            status: status.into(),
            decided_by: by.map(String::from),
        }
    }

    #[test]
    fn request_messages() {
        assert_eq!(
            describe(&r("pending", None)),
            "Request #7 waiting for you\nnisaba · root command\n\nnix-collect-garbage -d\n\nWhy: the disk is full\n\
             Decision model: APPROVE · Incident #3"
        );
        let done = settled(&r("done", Some("pi-telegram")));
        assert!(done.starts_with("Request #7\nnisaba"), "{done}");
        assert!(done.ends_with("✅ Approved here"), "{done}");
        assert!(
            settled(&r("denied", Some("twins"))).ends_with("❌ Denied with pi-approve (twins)")
        );
    }

    #[test]
    fn incident_topics() {
        let mut i = Incident {
            id: 12,
            title: "Sonarr keeps restarting".into(),
            status: "open".into(),
            severity: "warning".into(),
            host: Some("nisaba".into()),
            service: Some("sonarr.service".into()),
            symptom: "failed 3 times".into(),
            resolution: None,
            pr_url: None,
        };
        assert_eq!(topic_name(&i, ""), "#12 Sonarr keeps restarting");
        assert_eq!(
            opening(&i),
            "Incident #12 opened (warning)\nnisaba · sonarr.service\n\nSonarr keeps restarting\n\nSeen: failed 3 times"
        );
        i.status = "resolved".into();
        i.resolution = Some("restarted after the backup".into());
        assert_eq!(
            closing(&i),
            ("✅ Resolved: restarted after the backup".to_string(), "✅ ")
        );
        i.title = "x".repeat(300);
        assert_eq!(topic_name(&i, "✅ ").chars().count(), 128);
    }

    #[test]
    fn the_owner_in_a_topic_reaches_the_agent_tagged() {
        let topics = BTreeMap::from([(
            12,
            Topic {
                thread: 55,
                closed: false,
            },
        )]);
        assert_eq!(
            for_agent("why?", Some(55), &topics),
            json!({ "text": "why?", "incident": 12 })
        );
        assert_eq!(
            for_agent("hello", Some(9), &topics),
            json!({ "text": "hello" })
        );
        assert_eq!(
            for_agent("hello", None, &topics),
            json!({ "text": "hello" })
        );
    }

    #[test]
    fn long_text_is_split() {
        let text = "x".repeat(9000);
        let parts = chunks(&text);
        assert_eq!(parts.len(), 3);
        assert!(parts.iter().all(|p| p.chars().count() <= 4000));
        assert_eq!(parts.concat(), text);
    }
}
