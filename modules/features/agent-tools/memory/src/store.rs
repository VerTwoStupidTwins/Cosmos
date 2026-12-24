//! The truth: every point (item, topic, exchange) and every change to an item, in PostgreSQL. The knowledge chunks
//! live beside them in the same database, so anything derived is always rebuildable from what is here — and one SQL
//! surface answers queries that span both.
//!
//! Migrations are versioned and additive: add an entry to `MIGRATIONS`, never edit one that has run.

use anyhow::{Context as _, Result, bail};
use chrono::{DateTime, Utc};
use serde::Serialize;
use serde_json::{Value, json};
use tokio_postgres::{Client, NoTls, Row, Transaction};

pub const KINDS: &[&str] = &["fact", "preference", "procedure", "idea", "plan", "decision", "commitment"];
pub const STATUSES: &[&str] = &["open", "parked", "in_progress", "done", "dropped"];

/// Ideas, plans and commitments move through statuses; the other kinds just hold.
pub fn has_status(kind: &str) -> bool {
    matches!(kind, "idea" | "plan" | "commitment")
}

#[derive(Clone, Debug, Serialize)]
pub struct Point {
    pub id: i64,
    #[serde(rename = "type")]
    pub kind_of: String,
    pub kind: Option<String>,
    pub status: Option<String>,
    pub core: bool,
    pub retracted: bool,
    pub content: String,
    pub room: Option<String>,
    pub links: Vec<i64>,
    /// Labels such as where it came from ("campaign"), so an idea from one part of the owner's life shows its origin.
    pub tags: Vec<String>,
    pub created: String,
    pub updated: String,
    #[serde(skip)]
    pub version: i64,
}

impl Point {
    pub fn created_at(&self) -> i64 {
        DateTime::parse_from_rfc3339(&self.created).map(|t| t.timestamp()).unwrap_or(0)
    }
    pub fn date(&self) -> String {
        self.created.get(..10).unwrap_or_default().to_string()
    }
    /// The fields a change records before and after.
    fn snapshot(&self) -> Value {
        json!({ "kind": self.kind, "status": self.status, "core": self.core, "content": self.content,
                "links": self.links, "retracted": self.retracted, "tags": self.tags })
    }
}

const POINT_FIELDS: &str = "id, type, kind, status, core, retracted, content, room, links, created, updated, version, tags";

fn row_point(r: &Row) -> Point {
    Point {
        id: r.get(0),
        kind_of: r.get(1),
        kind: r.get(2),
        status: r.get(3),
        core: r.get(4),
        retracted: r.get(5),
        content: r.get(6),
        room: r.get(7),
        links: r.get(8),
        created: stamp(r.get::<_, DateTime<Utc>>(9)),
        updated: stamp(r.get::<_, DateTime<Utc>>(10)),
        version: r.get(11),
        tags: r.get(12),
    }
}

/// A change to an item, as the agent announces it.
#[derive(Clone, Debug, Serialize)]
pub struct Change {
    pub change: i64,
    pub item: i64,
    pub action: String,
    pub origin: String,
    pub before: Option<Value>,
    pub after: Value,
    pub undoes: Option<i64>,
    /// The notice of the change this one undoes, so the agent can answer in its thread.
    pub thread_of: Option<String>,
    pub notice_text: String,
    pub at: String,
}

/// What an item should become; `None` leaves a field as it is.
#[derive(Default, Debug, Clone)]
pub struct Patch {
    pub kind: Option<String>,
    pub status: Option<String>,
    pub core: Option<bool>,
    pub content: Option<String>,
    pub links: Option<Vec<i64>>,
    pub tags: Option<Vec<String>>,
}

/// The write-side clock: a typed timestamp, so every `$n::timestamptz` parameter gets one. Display strings
/// come from `stamp()` at the edge, exactly as they did on SQLite.
pub fn now() -> DateTime<Utc> {
    Utc::now()
}

fn stamp(ts: DateTime<Utc>) -> String {
    ts.to_rfc3339_opts(chrono::SecondsFormat::Secs, true)
}

/// Tags as stored: trimmed, lower case, spaces as dashes, each once, at most eight of up to 40 characters.
pub fn clean_tags(tags: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for t in tags {
        let t: String = t.trim().trim_start_matches('#').to_lowercase().split_whitespace().collect::<Vec<_>>().join("-");
        let t: String = t.chars().take(40).collect();
        if !t.is_empty() && !out.contains(&t) && out.len() < 8 {
            out.push(t);
        }
    }
    out
}

fn tag_text(after: &Value) -> String {
    let tags: Vec<&str> = after["tags"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
    if tags.is_empty() { String::new() } else { format!(" [{}]", tags.join(", ")) }
}

fn status_word(status: &str) -> String {
    status.replace('_', " ")
}

/// The line the Memory room shows for a change.
pub fn notice_text(action: &str, item: i64, before: Option<&Value>, after: &Value, undo: bool) -> String {
    let kind = after["kind"].as_str().unwrap_or("item");
    let content = after["content"].as_str().unwrap_or("");
    let status = after["status"].as_str().map(|s| format!(" ({})", status_word(s))).unwrap_or_default();
    let core = if after["core"] == json!(true) { " ⭐" } else { "" };
    let tags = tag_text(after);
    let prefix = if undo { "↩ Undone. " } else { "" };
    match action {
        "create" => format!("{prefix}🧠 New {kind} #{item}{status}{core}{tags}: {content}"),
        "retract" => format!("{prefix}🗑 Retracted {kind} #{item}: {content}"),
        "restore" => format!("{prefix}♻ Restored {kind} #{item}{status}{core}{tags}: {content}"),
        _ => {
            let before = before.cloned().unwrap_or(Value::Null);
            let mut what = Vec::new();
            if before["status"] != after["status"] {
                let from = before["status"].as_str().map(status_word).unwrap_or("none".into());
                let to = after["status"].as_str().map(status_word).unwrap_or("none".into());
                what.push(format!("{from} → {to}"));
            }
            if before["kind"] != after["kind"] {
                what.push(format!("now a {kind}"));
            }
            if before["core"] != after["core"] {
                what.push(if after["core"] == json!(true) { "now core ⭐".into() } else { "no longer core".into() });
            }
            if before["links"] != after["links"] {
                let links: Vec<String> =
                    after["links"].as_array().into_iter().flatten().map(|l| format!("#{l}")).collect();
                what.push(format!("linked to {}", if links.is_empty() { "nothing".into() } else { links.join(", ") }));
            }
            if before["tags"] != after["tags"] && !(before["tags"].is_null() && after["tags"] == json!([])) {
                what.push(if tags.is_empty() { "no tags".into() } else { format!("tagged{tags}") });
            }
            let what = if what.is_empty() { String::new() } else { format!(" ({})", what.join("; ")) };
            format!("{prefix}🧠 Updated {kind} #{item}{what}: {content}")
        }
    }
}

/// Versioned migrations, applied in order by [`Store::migrate`]. Additive only: a released entry is never edited.
static MIGRATIONS: &[(i64, &str)] = &[(1, include_str!("schema.sql"))];

pub struct Store {
    db: Client,
}

impl Store {
    /// Connects over the local socket and keeps the connection task alive; `dsn` is a libpq connection string.
    pub async fn connect(dsn: &str) -> Result<Self> {
        let (db, connection) = tokio_postgres::connect(dsn, NoTls)
            .await
            .with_context(|| format!("connecting to the memory database at {dsn}"))?;
        tokio::spawn(async move {
            if let Err(e) = connection.await {
                eprintln!("memory: postgres connection lost: {e}");
            }
        });
        Ok(Self { db })
    }

    /// The underlying client, for the index and for tools that query across schemas.
    pub fn client(&self) -> &Client {
        &self.db
    }

    /// Applies every migration not yet recorded, then grants the reader and writer roles access to the memory and
    /// knowledge schemas. Roles are per host and may be absent (a laptop running `memory` by hand), so a missing
    /// role is reported, not an error; running migrate again after adding one picks it up.
    pub async fn migrate(&self, readers: &[String], writers: &[String]) -> Result<()> {
        self.db
            .batch_execute(
                "CREATE SCHEMA IF NOT EXISTS memory; CREATE SCHEMA IF NOT EXISTS knowledge; CREATE SCHEMA IF NOT EXISTS events;\n\
                 CREATE TABLE IF NOT EXISTS memory.schema_version (version BIGINT PRIMARY KEY)",
            )
            .await?;
        let applied: i64 = self
            .db
            .query_one("SELECT coalesce(max(version), 0) FROM memory.schema_version", &[])
            .await?
            .get(0);
        for (version, sql) in MIGRATIONS.iter().filter(|(v, _)| *v > applied) {
            self.db.batch_execute(sql).await.with_context(|| format!("applying migration {version}"))?;
            self.db.execute("INSERT INTO memory.schema_version (version) VALUES ($1)", &[&version]).await?;
        }
        let mut granted: Vec<String> = Vec::new();
        for role in readers.iter().map(String::as_str).chain(writers.iter().map(String::as_str)) {
            let exists: bool = self
                .db
                .query_one("SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = $1)", &[&role.to_string()])
                .await?
                .get(0);
            if !exists {
                eprintln!("memory: role {role} does not exist yet; its grants wait for the next migrate");
                continue;
            }
            let privs = if writers.iter().any(|w| w == role) { "SELECT, INSERT, UPDATE, DELETE" } else { "SELECT" };
            self.db
                .batch_execute(&format!(
                    "GRANT USAGE ON SCHEMA memory, knowledge, events TO {role};\n\
                     GRANT {privs} ON ALL TABLES IN SCHEMA memory, knowledge TO {role};\n\
                     GRANT USAGE ON ALL SEQUENCES IN SCHEMA memory, knowledge TO {role};"
                ))
                .await
                .with_context(|| format!("granting {role} access"))?;
            granted.push(role.to_string());
        }
        if !granted.is_empty() {
            let writing = granted.iter().any(|r| writers.iter().any(|w| w == r));
            eprintln!("memory: granted {} ({})", granted.join(", "), if writing { "read and write" } else { "read" });
        }
        Ok(())
    }

    pub async fn transaction(&mut self) -> Result<Transaction<'_>> {
        Ok(self.db.transaction().await?)
    }

    // ---- points

    /// Open threads gone quiet: ideas, plans and commitments still open or parked, unchanged for `days` and not shown
    /// in the last `renudge_days`, oldest first. Marks them shown.
    pub async fn stale_threads(&self, days: i64, renudge_days: i64, limit: i64) -> Result<Vec<Point>> {
        let ago = |d: i64| (Utc::now() - chrono::Duration::days(d)).to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
        let rows = self
            .db
            .query(
                &format!(
                    "SELECT {POINT_FIELDS} FROM memory.points WHERE type = 'item' AND retracted = false\n\
                       AND kind IN ('idea', 'plan', 'commitment') AND status IN ('open', 'parked')\n\
                       AND updated < ($1)::text::timestamptz AND (nudged IS NULL OR nudged < ($2)::text::timestamptz)\n\
                     ORDER BY updated LIMIT $3"
                ),
                &[&ago(days), &ago(renudge_days), &limit],
            )
            .await?;
        let points: Vec<Point> = rows.iter().map(row_point).collect();
        for p in &points {
            self.db.execute("UPDATE memory.points SET nudged = $1::timestamptz WHERE id = $2", &[&now(), &p.id]).await?;
        }
        Ok(points)
    }

    pub async fn get(&self, id: i64) -> Result<Option<Point>> {
        Ok(self.db.query(&format!("SELECT {POINT_FIELDS} FROM memory.points WHERE id = $1"), &[&id]).await?.first().map(row_point))
    }

    /// The points with these ids that still exist and aren't retracted, in the order asked.
    pub async fn get_many(&self, ids: &[i64]) -> Result<Vec<Point>> {
        let rows = self
            .db
            .query(&format!("SELECT {POINT_FIELDS} FROM memory.points WHERE id = ANY($1) AND retracted = false"), &[&ids.to_vec()])
            .await?;
        let mut out = Vec::new();
        for id in ids {
            if let Some(r) = rows.iter().find(|r| r.get::<_, i64>(0) == *id) {
                out.push(row_point(r));
            }
        }
        Ok(out)
    }

    pub async fn items(&self, kind: Option<&str>, status: Option<&str>, core: Option<bool>, limit: i64) -> Result<Vec<Point>> {
        let rows = self
            .db
            .query(
                &format!(
                    "SELECT {POINT_FIELDS} FROM memory.points WHERE type = 'item' AND retracted = false\n\
                       AND ($1::text IS NULL OR kind = $1) AND ($2::text IS NULL OR status = $2) AND ($3::bool IS NULL OR core = $3)\n\
                     ORDER BY updated DESC LIMIT $4"
                ),
                &[&kind.map(str::to_string), &status.map(str::to_string), &core, &limit],
            )
            .await?;
        Ok(rows.iter().map(row_point).collect())
    }

    pub async fn history(&self, item: i64) -> Result<Vec<Value>> {
        let rows = self
            .db
            .query(
                "SELECT id, action, origin, at, before, after, undone_by FROM memory.changes WHERE item = $1 ORDER BY id",
                &[&item],
            )
            .await?;
        Ok(rows.iter()
            .map(|r| {
                let before: Option<Value> = r.get(4);
                let after: Value = r.get(5);
                json!({
                    "change": r.get::<_, i64>(0), "action": r.get::<_, String>(1), "origin": r.get::<_, String>(2),
                    "at": stamp(r.get::<_, DateTime<Utc>>(3)),
                    "before": before
                        .map(|b| json!({"status": b["status"], "content": b["content"]})),
                    "after": json!({"status": after["status"], "content": after["content"]}),
                    "undone": r.get::<_, Option<i64>>(6).is_some(),
                })
            })
            .collect())
    }

    // ---- exchanges, topics and consolidation

    /// Stores one exchange; the same Matrix event again returns the first one's id.
    pub async fn add_exchange(&self, room: &str, event: &str, content: &str, tags: &[String], at: Option<&str>) -> Result<(i64, bool)> {
        let existing = self
            .db
            .query_opt("SELECT id FROM memory.points WHERE type = 'exchange' AND source_event = $1", &[&event.to_string()])
            .await?;
        if let Some(r) = existing {
            return Ok((r.get(0), false));
        }
        let at = at
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok())
            .map(|d| d.with_timezone(&Utc))
            .unwrap_or_else(now);
        let row = self
            .db
            .query_one(
                "INSERT INTO memory.points (type, content, room, source_event, tags, created, updated)\n\
                 VALUES ('exchange', $1, $2, $3, $4, $5::timestamptz, $5::timestamptz) RETURNING id",
                &[&content.to_string(), &room.to_string(), &event.to_string(), &clean_tags(tags), &at],
            )
            .await?;
        Ok((row.get(0), true))
    }

    /// A room's exchanges after the last consolidated one, oldest first.
    pub async fn unconsolidated(&self, room: &str, limit: i64) -> Result<Vec<Point>> {
        let rows = self
            .db
            .query(
                &format!(
                    "SELECT {POINT_FIELDS} FROM memory.points WHERE type = 'exchange' AND room = $1\n\
                       AND id > COALESCE((SELECT upto FROM memory.consolidated WHERE room = $1), 0)\n\
                     ORDER BY id LIMIT $2"
                ),
                &[&room.to_string(), &limit],
            )
            .await?;
        Ok(rows.iter().map(row_point).collect())
    }

    // ---- items

    /// Records a change and links it to the change it undoes; returns its id.
    async fn record(
        tx: &Transaction<'_>,
        item: i64,
        action: &str,
        before: Option<&Value>,
        after: &Value,
        origin: &str,
        undoes: Option<i64>,
    ) -> Result<i64> {
        let at = now();
        let row = tx
            .query_one(
                "INSERT INTO memory.changes (item, action, before, after, origin, at, undoes) VALUES ($1, $2, ($3)::text::jsonb, ($4)::text::jsonb, $5, $6::timestamptz, $7) RETURNING id",
                &[&item, &action.to_string(), &before.map(|b| b.to_string()), &after.to_string(), &origin.to_string(), &at, &undoes],
            )
            .await?;
        let id: i64 = row.get(0);
        if let Some(undone) = undoes {
            tx.execute("UPDATE memory.changes SET undone_by = $1 WHERE id = $2", &[&id, &undone]).await?;
        }
        Ok(id)
    }

    async fn get_in(tx: &Transaction<'_>, id: i64) -> Result<Option<Point>> {
        Ok(tx.query(&format!("SELECT {POINT_FIELDS} FROM memory.points WHERE id = $1"), &[&id]).await?.first().map(row_point))
    }

    pub async fn insert_topic(tx: &Transaction<'_>, room: &str, summary: &str, exchanges: &[i64]) -> Result<i64> {
        let at = now();
        let row = tx
            .query_one(
                "INSERT INTO memory.points (type, content, room, links, created, updated) VALUES ('topic', $1, $2, $3, $4::timestamptz, $4::timestamptz) RETURNING id",
                &[&summary.to_string(), &room.to_string(), &exchanges.to_vec(), &at],
            )
            .await?;
        Ok(row.get(0))
    }

    pub async fn mark_consolidated(tx: &Transaction<'_>, room: &str, upto: i64) -> Result<()> {
        tx.execute(
            "INSERT INTO memory.consolidated (room, upto) VALUES ($1, $2) ON CONFLICT (room) DO UPDATE SET upto = excluded.upto",
            &[&room.to_string(), &upto],
        )
        .await?;
        Ok(())
    }

    fn check(kind: &str, status: Option<&str>) -> Result<Option<String>> {
        if !KINDS.contains(&kind) {
            bail!("kind must be one of {}", KINDS.join(", "));
        }
        match status {
            _ if !has_status(kind) => Ok(None),
            None => Ok(Some("open".into())),
            Some(s) if STATUSES.contains(&s) => Ok(Some(s.into())),
            Some(s) => bail!("status {s:?} must be one of {}", STATUSES.join(", ")),
        }
    }

    /// A new item, in the caller's transaction. Returns the change id.
    #[allow(clippy::too_many_arguments)]
    pub async fn create_item(
        tx: &Transaction<'_>,
        kind: &str,
        content: &str,
        status: Option<&str>,
        core: bool,
        links: &[i64],
        tags: &[String],
        room: Option<&str>,
        origin: &str,
    ) -> Result<i64> {
        let content = content.trim();
        if content.is_empty() {
            bail!("an item needs content");
        }
        let status = Self::check(kind, status)?;
        let at = now();
        let row = tx
            .query_one(
                "INSERT INTO memory.points (type, kind, status, core, content, room, links, tags, created, updated)\n\
                 VALUES ('item', $1, $2, $3, $4, $5, $6, $7, $8::timestamptz, $8::timestamptz) RETURNING id",
                &[&kind.to_string(), &status, &core, &content.to_string(), &room.map(str::to_string), &links.to_vec(), &clean_tags(tags), &at],
            )
            .await?;
        let id: i64 = row.get(0);
        let after = Self::get_in(tx, id).await?.context("vanished")?.snapshot();
        Self::record(tx, id, "create", None, &after, origin, None).await
    }

    /// Changes an item. Returns the change id, or None when nothing changed.
    pub async fn update_item(tx: &Transaction<'_>, id: i64, patch: &Patch, origin: &str, undoes: Option<i64>) -> Result<Option<i64>> {
        let point = Self::get_in(tx, id).await?.filter(|p| p.kind_of == "item").with_context(|| format!("there is no item #{id}"))?;
        if point.retracted && undoes.is_none() {
            bail!("item #{id} is retracted");
        }
        let kind = patch.kind.clone().or(point.kind.clone()).unwrap_or_else(|| "fact".into());
        let wanted_status = patch.status.as_deref().or(point.status.as_deref()).filter(|s| *s != "none");
        let status = Self::check(&kind, wanted_status)?;
        let content = patch.content.as_deref().map(str::trim).filter(|c| !c.is_empty()).unwrap_or(&point.content).to_string();
        let core = patch.core.unwrap_or(point.core);
        let links = patch.links.clone().unwrap_or(point.links.clone());
        let tags = patch.tags.as_deref().map(clean_tags).unwrap_or(point.tags.clone());
        let before = point.snapshot();
        let at = now();
        tx.execute(
            "UPDATE memory.points SET kind = $1, status = $2, core = $3, content = $4, links = $5, updated = $6::timestamptz, tags = $7, indexed = NULL,\n\
             version = version + 1 WHERE id = $8",
            &[&kind, &status, &core, &content, &links.to_vec(), &at, &tags, &id],
        )
        .await?;
        let after = Self::get_in(tx, id).await?.context("vanished")?.snapshot();
        if after == before {
            return Ok(None);
        }
        Ok(Some(Self::record(tx, id, "update", Some(&before), &after, origin, undoes).await?))
    }

    pub async fn set_retracted(tx: &Transaction<'_>, id: i64, retracted: bool, origin: &str, undoes: Option<i64>) -> Result<i64> {
        let point = Self::get_in(tx, id).await?.filter(|p| p.kind_of == "item").with_context(|| format!("there is no item #{id}"))?;
        if point.retracted == retracted {
            bail!("item #{id} is already {}", if retracted { "retracted" } else { "current" });
        }
        let before = point.snapshot();
        let at = now();
        tx.execute(
            "UPDATE memory.points SET retracted = $1, updated = $2::timestamptz, indexed = NULL, version = version + 1 WHERE id = $3",
            &[&retracted, &at, &id],
        )
        .await?;
        let after = Self::get_in(tx, id).await?.context("vanished")?.snapshot();
        Self::record(tx, id, if retracted { "retract" } else { "restore" }, Some(&before), &after, origin, undoes).await
    }

    /// Undoes one change, in a change of its own.
    pub async fn undo(&mut self, change: i64) -> Result<i64> {
        let tx = self.db.transaction().await?;
        let row = tx
            .query_opt("SELECT item, action, before, undone_by FROM memory.changes WHERE id = $1", &[&change])
            .await?
            .context("there is no such change")?;
        let (item, action, before, undone_by): (i64, String, Option<Value>, Option<i64>) =
            (row.get(0), row.get(1), row.get(2), row.get(3));
        if undone_by.is_some() {
            bail!("that change was already undone");
        }
        let id = match action.as_str() {
            "create" => Self::set_retracted(&tx, item, true, "undo", Some(change)).await?,
            "retract" => Self::set_retracted(&tx, item, false, "undo", Some(change)).await?,
            "restore" => Self::set_retracted(&tx, item, true, "undo", Some(change)).await?,
            _ => {
                let b: Value = before.context("no before state")?;
                let patch = Patch {
                    kind: b["kind"].as_str().map(Into::into),
                    status: Some(b["status"].as_str().unwrap_or("none").into()),
                    core: b["core"].as_bool(),
                    content: b["content"].as_str().map(Into::into),
                    links: serde_json::from_value(b["links"].clone()).ok(),
                    tags: serde_json::from_value(b["tags"].clone()).ok(),
                };
                Self::update_item(&tx, item, &patch, "undo", Some(change))
                    .await?
                    .context("nothing to undo: it is already as it was")?
            }
        };
        tx.commit().await?;
        Ok(id)
    }

    /// Items created or changed since a time, such as those saved during a session being consolidated.
    pub async fn items_changed_since(&self, since: &str, limit: i64) -> Result<Vec<i64>> {
        let rows = self
            .db
            .query(
                "SELECT DISTINCT c.item FROM memory.changes c JOIN memory.points p ON p.id = c.item\n\
                 WHERE c.at >= ($1)::text::timestamptz AND p.retracted = false ORDER BY c.item LIMIT $2",
                &[&since.to_string(), &limit],
            )
            .await?;
        Ok(rows.iter().map(|r| r.get(0)).collect())
    }

    // ---- announcements

    fn change_row(r: &Row) -> Change {
        let before: Option<Value> = r.get(4);
        let after: Value = r.get(5);
        let action: String = r.get(2);
        let undoes: Option<i64> = r.get(6);
        let item: i64 = r.get(1);
        Change {
            change: r.get(0),
            item,
            notice_text: notice_text(&action, item, before.as_ref(), &after, undoes.is_some()),
            at: stamp(r.get::<_, DateTime<Utc>>(8)),
            action,
            origin: r.get(3),
            before,
            after,
            undoes,
            thread_of: r.get(7),
        }
    }

    const CHANGE_FIELDS: &str = "c.id, c.item, c.action, c.origin, c.before, c.after, c.undoes,\n\
        (SELECT notice FROM memory.changes u WHERE u.id = c.undoes), c.at";

    pub async fn unannounced(&self) -> Result<Vec<Change>> {
        let rows = self
            .db
            .query(&format!("SELECT {} FROM memory.changes c WHERE c.notice IS NULL ORDER BY c.id LIMIT 50", Self::CHANGE_FIELDS), &[])
            .await?;
        Ok(rows.iter().map(Self::change_row).collect())
    }

    /// What's stored, read-only, for the owner's status page: per conversation (room or chat:<id>) its exchanges,
    /// how many are consolidated and its topics; items by kind and status; points waiting to be indexed; and the
    /// latest changes.
    pub async fn status(&self, recent: i64) -> Result<Value> {
        let conversations = self
            .db
            .query(
                "SELECT p.room, count(*), max(p.created), coalesce(max(c.upto), 0),\n\
                    sum(CASE WHEN p.id <= coalesce(c.upto, 0) THEN 1 ELSE 0 END)::bigint,\n\
                    (SELECT count(*) FROM memory.points t WHERE t.type = 'topic' AND t.room = p.room)\n\
             FROM memory.points p LEFT JOIN memory.consolidated c ON c.room = p.room\n\
             WHERE p.type = 'exchange' GROUP BY p.room ORDER BY max(p.created) DESC",
                &[],
            )
            .await?;
        let conversations: Vec<Value> = conversations
            .iter()
            .map(|r| {
                json!({
                    "room": r.get::<_, Option<String>>(0),
                    "exchanges": r.get::<_, i64>(1),
                    "last": stamp(r.get::<_, DateTime<Utc>>(2)),
                    "consolidated": r.get::<_, i64>(4),
                    "topics": r.get::<_, i64>(5),
                })
            })
            .collect();
        let items = self
            .db
            .query(
                "SELECT kind, coalesce(status, ''), count(*) FROM memory.points WHERE type = 'item' AND retracted = false\n\
                 GROUP BY kind, status ORDER BY kind, status",
                &[],
            )
            .await?;
        let items: Vec<Value> = items
            .iter()
            .map(|r| json!({ "kind": r.get::<_, Option<String>>(0), "status": r.get::<_, String>(1), "count": r.get::<_, i64>(2) }))
            .collect();
        async fn count(db: &Client, sql: &str) -> Result<i64> {
            Ok(db.query_one(sql, &[]).await?.get(0))
        }
        let rows = self
            .db
            .query(&format!("SELECT {} FROM memory.changes c ORDER BY c.id DESC LIMIT $1", Self::CHANGE_FIELDS), &[&recent])
            .await?;
        let changes: Vec<Change> = rows.iter().map(Self::change_row).collect();
        Ok(json!({
            "conversations": conversations,
            "items": items,
            "core": count(&self.db, "SELECT count(*) FROM memory.points WHERE type = 'item' AND retracted = false AND core").await?,
            "retracted": count(&self.db, "SELECT count(*) FROM memory.points WHERE type = 'item' AND retracted").await?,
            "unindexed": count(&self.db, "SELECT count(*) FROM memory.points WHERE indexed IS NULL").await?,
            "unannounced": count(&self.db, "SELECT count(*) FROM memory.changes WHERE notice IS NULL").await?,
            "changes": changes,
        }))
    }

    pub async fn announced(&self, change: i64, event: &str) -> Result<()> {
        self.db.execute("UPDATE memory.changes SET notice = $1 WHERE id = $2", &[&event.to_string(), &change]).await?;
        Ok(())
    }

    pub async fn change_by_notice(&self, event: &str) -> Result<Option<Change>> {
        Ok(self
            .db
            .query(&format!("SELECT {} FROM memory.changes c WHERE c.notice = $1", Self::CHANGE_FIELDS), &[&event.to_string()])
            .await?
            .first()
            .map(Self::change_row))
    }

    /// Changes made since a time, oldest first: the evening digest, and what the owner can ask to undo.
    pub async fn changes_since(&self, since: &str, limit: i64) -> Result<Vec<Change>> {
        let rows = self
            .db
            .query(
                &format!("SELECT {} FROM memory.changes c WHERE c.at >= ($1)::text::timestamptz ORDER BY c.id LIMIT $2", Self::CHANGE_FIELDS),
                &[&since.to_string(), &limit],
            )
            .await?;
        Ok(rows.iter().map(Self::change_row).collect())
    }

    /// Conversations with exchanges not consolidated yet whose last exchange is older than `before`: they've gone quiet.
    pub async fn quiet_rooms(&self, before: &str) -> Result<Vec<String>> {
        let rows = self
            .db
            .query(
                "SELECT p.room FROM memory.points p LEFT JOIN memory.consolidated c ON c.room = p.room\n\
                 WHERE p.type = 'exchange' AND p.room IS NOT NULL\n\
                 GROUP BY p.room\n\
                 HAVING max(p.id) > coalesce(max(c.upto), 0) AND max(p.created) < ($1)::text::timestamptz\n\
                 ORDER BY max(p.created)",
                &[&before.to_string()],
            )
            .await?;
        Ok(rows.iter().map(|r| r.get(0)).collect())
    }

    pub async fn change(&self, id: i64) -> Result<Option<Change>> {
        Ok(self
            .db
            .query(&format!("SELECT {} FROM memory.changes c WHERE c.id = $1", Self::CHANGE_FIELDS), &[&id])
            .await?
            .first()
            .map(Self::change_row))
    }

    // ---- indexing

    /// Points to (re)index with `model`: new, changed, retracted (to delete), or indexed with another model.
    pub async fn needs_index(&self, model: &str, limit: i64) -> Result<Vec<Point>> {
        let rows = self
            .db
            .query(
                &format!("SELECT {POINT_FIELDS} FROM memory.points WHERE indexed IS NULL OR indexed != $1 ORDER BY id LIMIT $2"),
                &[&model.to_string(), &limit],
            )
            .await?;
        Ok(rows.iter().map(row_point).collect())
    }

    /// Marks these (id, version) pairs indexed; a point changed since keeps waiting.
    pub async fn mark_indexed(&mut self, points: &[(i64, i64)], model: &str) -> Result<()> {
        let tx = self.db.transaction().await?;
        for (id, version) in points {
            tx.execute("UPDATE memory.points SET indexed = $1 WHERE id = $2 AND version = $3", &[&model.to_string(), id, version]).await?;
        }
        tx.commit().await?;
        Ok(())
    }

    pub async fn mark_all_unindexed(&self) -> Result<()> {
        self.db.execute("UPDATE memory.points SET indexed = NULL", &[]).await?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Pure logic: no database, so it runs everywhere.
    #[test]
    fn tags_clean_and_notices_read() {
        let tags = ["Campaign".to_string(), " #Vantle ".into(), "campaign".into(), "".into(), "rib towns".into()];
        assert_eq!(clean_tags(&tags), vec!["campaign", "vantle", "rib-towns"]);
        let after = json!({ "kind": "idea", "status": "open", "core": false, "content": "x", "links": [], "tags": ["a"], "retracted": false });
        assert!(notice_text("create", 7, None, &after, false).contains("(open) [a]: x"), "{}", notice_text("create", 7, None, &after, false));
        let before = json!({ "kind": "idea", "status": "open", "core": false, "content": "x", "links": [], "tags": [], "retracted": false });
        assert!(notice_text("update", 7, Some(&before), &after, false).contains("(tagged [a])"));
    }

    /// The database tests run against a live PostgreSQL when TEST_DATABASE names one — the sandboxed build has no
    /// server and skips them: `TEST_DATABASE='host=/run/postgresql dbname=homelab' cargo test`.
    async fn store() -> Option<Store> {
        let dsn = std::env::var("TEST_DATABASE").ok()?;
        let s = Store::connect(&dsn).await.ok()?;
        s.migrate(&[], &[]).await.ok()?;
        Some(s)
    }

    async fn fresh(s: &Store) {
        s.client()
            .batch_execute("TRUNCATE memory.points, memory.changes, memory.consolidated RESTART IDENTITY")
            .await
            .unwrap();
    }

    #[tokio::test]
    async fn the_store_keeps_its_promises() {
        let Some(mut s) = store().await else {
            eprintln!("TEST_DATABASE unset; skipping the database tests");
            return;
        };

        // ---- create, update, undo, retract
        fresh(&s).await;
        let tx = s.transaction().await.unwrap();
        let c1 = Store::create_item(&tx, "idea", "Separate ducts per P100.", None, false, &[], &[], None, "test").await.unwrap();
        tx.commit().await.unwrap();
        let item = s.unannounced().await.unwrap()[0].item;
        assert_eq!(s.get(item).await.unwrap().unwrap().status.as_deref(), Some("open"));

        let tx = s.transaction().await.unwrap();
        let patch = Patch { status: Some("in_progress".into()), ..Default::default() };
        let c2 = Store::update_item(&tx, item, &patch, "test", None).await.unwrap().unwrap();
        tx.commit().await.unwrap();
        let changes = s.unannounced().await.unwrap();
        assert_eq!(changes.len(), 2);
        assert!(changes[1].notice_text.contains("open → in progress"), "{}", changes[1].notice_text);

        s.announced(c2, "$notice2").await.unwrap();
        let undo = s.undo(c2).await.unwrap();
        assert_eq!(s.get(item).await.unwrap().unwrap().status.as_deref(), Some("open"));
        let u = s.change(undo).await.unwrap().unwrap();
        assert_eq!(u.thread_of.as_deref(), Some("$notice2"));
        assert!(u.notice_text.starts_with("↩ Undone."));
        assert!(s.undo(c2).await.is_err(), "undone twice");

        s.undo(c1).await.unwrap();
        assert!(s.get(item).await.unwrap().unwrap().retracted);
        assert!(s.get_many(&[item]).await.unwrap().is_empty());

        // ---- tags are cleaned, shown and undone
        fresh(&s).await;
        let tx = s.transaction().await.unwrap();
        let tags = vec!["Campaign".to_string(), " #Vantle ".into(), "campaign".into(), "".into(), "rib towns".into()];
        Store::create_item(&tx, "idea", "Towns hang from the god's ribs.", None, false, &[], &tags, None, "t").await.unwrap();
        tx.commit().await.unwrap();
        let created = &s.unannounced().await.unwrap()[0];
        let item = created.item;
        assert_eq!(s.get(item).await.unwrap().unwrap().tags, vec!["campaign", "vantle", "rib-towns"]);
        assert!(created.notice_text.contains("(open) [campaign, vantle, rib-towns]:"), "{}", created.notice_text);

        let tx = s.transaction().await.unwrap();
        let patch = Patch { tags: Some(vec!["campaign".into()]), ..Default::default() };
        let change = Store::update_item(&tx, item, &patch, "t", None).await.unwrap().unwrap();
        tx.commit().await.unwrap();
        let updated = s.change(change).await.unwrap().unwrap();
        assert!(updated.notice_text.contains("(tagged [campaign])"), "{}", updated.notice_text);
        s.undo(change).await.unwrap();
        assert_eq!(s.get(item).await.unwrap().unwrap().tags, vec!["campaign", "vantle", "rib-towns"]);

        let (exchange, _) = s.add_exchange("chat:9", "$t", "Owner: the god\nAgent: sleeps", &["campaign".into()], None).await.unwrap();
        assert_eq!(s.get(exchange).await.unwrap().unwrap().tags, vec!["campaign"]);

        // ---- statuses only where they belong
        fresh(&s).await;
        let tx = s.transaction().await.unwrap();
        Store::create_item(&tx, "fact", "nabu has two P100s.", Some("open"), false, &[], &[], None, "t").await.unwrap();
        assert!(Store::create_item(&tx, "idea", "x", Some("someday"), false, &[], &[], None, "t").await.is_err());
        assert!(Store::create_item(&tx, "feeling", "x", None, false, &[], &[], None, "t").await.is_err());
        tx.commit().await.unwrap();
        assert_eq!(s.items(Some("fact"), None, None, 10).await.unwrap()[0].status, None);

        // ---- exchanges and consolidation ranges
        fresh(&s).await;
        let (a, new) = s.add_exchange("!r", "$e1", "Owner: hi", &[], None).await.unwrap();
        assert!(new);
        assert_eq!(s.add_exchange("!r", "$e1", "Owner: hi", &[], None).await.unwrap(), (a, false));
        let (b, _) = s.add_exchange("!r", "$e2", "Owner: more", &[], None).await.unwrap();
        s.add_exchange("!other", "$e3", "Owner: elsewhere", &[], None).await.unwrap();
        assert_eq!(s.unconsolidated("!r", 10).await.unwrap().len(), 2);
        let tx = s.transaction().await.unwrap();
        Store::mark_consolidated(&tx, "!r", b).await.unwrap();
        tx.commit().await.unwrap();
        assert!(s.unconsolidated("!r", 10).await.unwrap().is_empty());
        assert_eq!(s.needs_index("m", 10).await.unwrap().len(), 3);
        s.mark_indexed(&[(a, 0), (b, 0)], "m").await.unwrap();
        assert_eq!(s.needs_index("m", 10).await.unwrap().len(), 1);
        assert_eq!(s.needs_index("other-model", 10).await.unwrap().len(), 3);

        // ---- quiet rooms are unconsolidated and old
        fresh(&s).await;
        s.add_exchange("old", "$o1", "Owner: a", &[], Some("2026-11-01T10:00:00Z")).await.unwrap();
        let (done, _) = s.add_exchange("done", "$d1", "Owner: b", &[], Some("2026-11-01T10:00:00Z")).await.unwrap();
        s.add_exchange("fresh", "$f1", "Owner: c", &[], Some("2026-11-01T12:00:00Z")).await.unwrap();
        let tx = s.transaction().await.unwrap();
        Store::mark_consolidated(&tx, "done", done).await.unwrap();
        tx.commit().await.unwrap();
        assert_eq!(s.quiet_rooms("2026-11-01T11:00:00Z").await.unwrap(), vec!["old".to_string()]);
        // A new exchange in a consolidated room makes it count again once it's quiet.
        s.add_exchange("done", "$d2", "Owner: d", &[], Some("2026-11-01T10:30:00Z")).await.unwrap();
        assert_eq!(s.quiet_rooms("2026-11-01T11:00:00Z").await.unwrap(), vec!["old".to_string(), "done".to_string()]);

        // ---- changes since, and undo by number
        fresh(&s).await;
        let tx = s.transaction().await.unwrap();
        let first = Store::create_item(&tx, "idea", "A duct for the P100s", None, false, &[], &[], None, "chat").await.unwrap();
        tx.commit().await.unwrap();
        let changes = s.changes_since("2000-01-01T00:00:00Z", 10).await.unwrap();
        assert_eq!(changes.iter().map(|c| c.change).collect::<Vec<_>>(), vec![first]);
        let undo = s.undo(first).await.unwrap();
        assert!(s.undo(first).await.is_err(), "a change is undone once");
        let changes = s.changes_since("2000-01-01T00:00:00Z", 10).await.unwrap();
        assert_eq!(changes.last().map(|c| (c.change, c.undoes)), Some((undo, Some(first))));
        assert!(s.changes_since("2999-01-01T00:00:00Z", 10).await.unwrap().is_empty());

        // ---- stale threads are shown once per period
        fresh(&s).await;
        let tx = s.transaction().await.unwrap();
        Store::create_item(&tx, "idea", "Per-card ducts.", Some("parked"), false, &[], &[], None, "t").await.unwrap();
        Store::create_item(&tx, "idea", "Fresh idea.", None, false, &[], &[], None, "t").await.unwrap();
        Store::create_item(&tx, "fact", "nabu has two P100s.", None, false, &[], &[], None, "t").await.unwrap();
        Store::create_item(&tx, "plan", "Done plan.", Some("done"), false, &[], &[], None, "t").await.unwrap();
        tx.commit().await.unwrap();
        s.client()
            .execute("UPDATE memory.points SET updated = '2026-01-01T00:00:00Z' WHERE content != 'Fresh idea.'", &[])
            .await
            .unwrap();
        let stale = s.stale_threads(30, 30, 7).await.unwrap();
        assert_eq!(stale.iter().map(|p| p.content.as_str()).collect::<Vec<_>>(), vec!["Per-card ducts."]);
        assert!(s.stale_threads(30, 30, 7).await.unwrap().is_empty(), "shown once, not again within 30 days");

        // ---- the status page counts what it should
        fresh(&s).await;
        s.add_exchange("chat:322", "$a", "Owner: hi\nAgent: hello", &[], None).await.unwrap();
        s.add_exchange("chat:322", "$b", "Owner: ducts?\nAgent: parked", &[], None).await.unwrap();
        s.add_exchange("!agent", "$c", "Owner: x\nAgent: y", &[], None).await.unwrap();
        let tx = s.transaction().await.unwrap();
        Store::create_item(&tx, "idea", "Per-card ducts.", Some("parked"), false, &[], &[], None, "t").await.unwrap();
        tx.commit().await.unwrap();
        s.client().execute("INSERT INTO memory.consolidated (room, upto) VALUES ('chat:322', 1)", &[]).await.unwrap();
        let status = s.status(5).await.unwrap();
        let chat = status["conversations"].as_array().unwrap().iter().find(|c| c["room"] == "chat:322").unwrap();
        assert_eq!((chat["exchanges"].as_i64(), chat["consolidated"].as_i64()), (Some(2), Some(1)));
        assert_eq!(status["items"][0]["status"], "parked");
        assert_eq!(status["changes"].as_array().unwrap().len(), 1);

        // ---- migrating again changes nothing and loses nothing
        s.migrate(&[], &[]).await.unwrap();
        assert!(s.get(1).await.unwrap().is_some());
    }
}