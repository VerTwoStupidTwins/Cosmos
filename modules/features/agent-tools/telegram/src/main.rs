//! The homelab agent's Telegram bridge, run as its own user (pi-telegram), the only holder of the bot's token:
//!
//! - It watches the hosts tool's approvals (pi_hosts) itself, and sends each new request to the owner with Approve
//!   and Deny buttons. A press calls decide() as this bridge's own database login, which the agent (pi) can't use, so
//!   the agent can neither press the button nor answer for the owner. The message is then rewritten with the outcome,
//!   however the request was answered (here, pi-approve, or a day's silence), so no stale buttons are left.
//! - Only the owner's account counts: anyone else's messages and presses are ignored.
//! - The agent sends the owner messages through a socket the bridge listens on (systemd passes it in, writable by
//!   pi), and the owner's messages go to the agent's own socket when it is running.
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
    /// The owner's Telegram account ID (also their chat with the bot).
    #[arg(long)]
    owner_file: PathBuf,
    /// The hosts tool's database, as this bridge's login (an approver there).
    #[arg(long, default_value = "host=/run/postgresql dbname=pi_hosts")]
    database: String,
    /// Where the bridge keeps its place in Telegram's updates and the messages it sent for requests.
    #[arg(long, default_value = "/var/lib/pi-telegram/state.json")]
    state: PathBuf,
    /// The agent's socket for the owner's messages.
    #[arg(long, default_value = "/run/pi-agent/inbox.sock")]
    agent_socket: PathBuf,
    /// How often to look for new and answered requests.
    #[arg(long, default_value_t = 5)]
    poll_seconds: u64,
}

#[derive(Serialize, Deserialize, Default)]
struct State {
    /// The next Telegram update to ask for.
    offset: i64,
    /// Requests announced and not yet settled: request number to message.
    announced: BTreeMap<i64, i64>,
}

struct Bridge {
    args: Args,
    http: reqwest::Client,
    api: String,
    owner: i64,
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
    decided_at: Option<String>,
}

const SELECT: &str = "SELECT id, host, kind, command, why, decision, incident_id, status, decided_by, \
     to_char(decided_at, 'HH24:MI') FROM approvals";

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
        decided_at: row.get(9),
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

/// The request's message: what, where, why, and what the decision model said.
fn describe(r: &Request) -> String {
    let mut text = format!(
        "Request #{} waiting for you\n{} · {}\n\n{}\n\nWhy: {}",
        r.id,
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

/// The same message once settled, without buttons.
fn settled(r: &Request) -> String {
    let at = r
        .decided_at
        .as_deref()
        .map(|t| format!(" at {t}"))
        .unwrap_or_default();
    let by = match r.decided_by.as_deref() {
        Some("pi-telegram") => " here".to_string(),
        Some(user) => format!(" with pi-approve ({user})"),
        None => String::new(),
    };
    let outcome = match r.status.as_str() {
        "approved" | "running" | "done" => format!("✅ Approved{by}{at}"),
        "denied" => format!("❌ Denied{by}{at}"),
        "expired" => "⌛ Expired: nobody answered within a day".to_string(),
        other => other.to_string(),
    };
    describe(r)
        .replacen("waiting for you", "", 1)
        .replace(&format!("#{} \n", r.id), &format!("#{}\n", r.id))
        + &format!("\n\n{outcome}")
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

    async fn send(&self, text: &str) -> Result<i64> {
        let mut last = 0;
        for part in chunks(text) {
            last = self
                .call(
                    "sendMessage",
                    json!({ "chat_id": self.owner, "text": part }),
                )
                .await?["message_id"]
                .as_i64()
                .unwrap_or(0);
        }
        Ok(last)
    }

    async fn db(&self) -> Result<Client> {
        let (client, connection) = tokio_postgres::connect(&self.args.database, NoTls).await?;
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

    /// New requests out, settled ones rewritten.
    async fn sync_requests(&self) -> Result<()> {
        let db = self.db().await?;
        let mut state = self.state.lock().await;
        let mut changed = false;
        let pending = db
            .query(&format!("{SELECT} WHERE status = 'pending' AND asked_at > now() - interval '24 hours' ORDER BY id"), &[])
            .await?;
        for row in &pending {
            let r = request(row);
            if state.announced.contains_key(&r.id) {
                continue;
            }
            let sent = self
                .call(
                    "sendMessage",
                    json!({ "chat_id": self.owner, "text": describe(&r), "reply_markup": buttons(r.id) }),
                )
                .await?;
            state
                .announced
                .insert(r.id, sent["message_id"].as_i64().unwrap_or(0));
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
                .query_opt(&format!("{SELECT} WHERE id = $1"), &[&id])
                .await?
            {
                let r = request(&row);
                if r.status == "pending" {
                    // Pending but over a day old: the hosts tool marks it expired when next asked.
                    let mut r = r;
                    r.status = "expired".into();
                    self.edit(message, &settled(&r)).await;
                } else {
                    self.edit(message, &settled(&r)).await;
                }
            }
            state.announced.remove(&id);
            changed = true;
        }
        if changed {
            self.save(&state).await?;
        }
        Ok(())
    }

    async fn edit(&self, message: i64, text: &str) {
        let body = json!({ "chat_id": self.owner, "message_id": message, "text": text });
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
        if from != self.owner {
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
        let db = self.db().await?;
        let said: String = db
            .query_one("SELECT decide($1, $2)", &[&number, &approve])
            .await?
            .get(0);
        eprintln!(
            "owner {}: {said}",
            if approve { "approved" } else { "denied" }
        );
        answer(&said.chars().take(190).collect::<String>()).await;
        self.sync_requests().await
    }

    /// A message from the owner: to the agent, if it is listening.
    async fn message(&self, message: &Value) -> Result<()> {
        let from = message["from"]["id"].as_i64().unwrap_or(0);
        if from != self.owner || message["chat"]["type"] != "private" {
            eprintln!("ignored a message from account {from}");
            return Ok(());
        }
        let Some(text) = message["text"].as_str() else {
            self.send("Only text for now.").await?;
            return Ok(());
        };
        let line =
            json!({ "text": text, "message_id": message["message_id"], "date": message["date"] });
        let delivered = async {
            let mut agent = UnixStream::connect(&self.args.agent_socket).await?;
            agent.write_all(format!("{line}\n").as_bytes()).await?;
            agent.shutdown().await?;
            anyhow::Ok(())
        }
        .await;
        if delivered.is_err() {
            self.send("The always-on agent isn't running yet. Approvals work here; for anything else, use pi-lugh.")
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

    async fn watch_requests(self: Arc<Self>) {
        loop {
            if let Err(e) = self.sync_requests().await {
                eprintln!("requests: {e:#}");
            }
            tokio::time::sleep(Duration::from_secs(self.args.poll_seconds)).await;
        }
    }

    /// The agent's messages: one JSON object per connection, {"text": ...}.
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
                    Ok(_) => match serde_json::from_slice::<Value>(&raw) {
                        Ok(v) if v["text"].is_string() => {
                            match bridge.send(v["text"].as_str().unwrap()).await {
                                Ok(id) => json!({ "ok": true, "message_id": id }),
                                Err(e) => json!({ "ok": false, "error": format!("{e:#}") }),
                            }
                        }
                        _ => json!({ "ok": false, "error": "send {\"text\": \"...\"}" }),
                    },
                };
                let _ = stream.write_all(format!("{reply}\n").as_bytes()).await;
            });
        }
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
    let state = match std::fs::read(&args.state) {
        Ok(raw) => serde_json::from_slice(&raw).unwrap_or_default(),
        Err(_) => State::default(),
    };
    let listener = passed_socket()?;
    let bridge = Arc::new(Bridge {
        api: format!("https://api.telegram.org/bot{token}"),
        http: reqwest::Client::builder().build()?,
        owner,
        state: Mutex::new(state),
        args,
    });
    eprintln!("started");
    tokio::join!(
        bridge.clone().poll_updates(),
        bridge.clone().watch_requests(),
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
            decided_at: Some("14:02".into()),
        }
    }

    #[test]
    fn messages() {
        assert_eq!(
            describe(&r("pending", None)),
            "Request #7 waiting for you\nnisaba · root command\n\nnix-collect-garbage -d\n\nWhy: the disk is full\n\
             Decision model: APPROVE · Incident #3"
        );
        let done = settled(&r("done", Some("pi-telegram")));
        assert!(done.starts_with("Request #7\nnisaba"), "{done}");
        assert!(done.ends_with("✅ Approved here at 14:02"), "{done}");
        assert!(
            settled(&r("denied", Some("twins")))
                .ends_with("❌ Denied with pi-approve (twins) at 14:02")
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
