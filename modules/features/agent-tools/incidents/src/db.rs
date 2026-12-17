//! The incident log in PostgreSQL: the schema, and every read and write the tools make. One connection per call over
//! the local socket, which costs a millisecond or two and never goes stale.

use anyhow::{Context, Result, bail};
use serde_json::{Map, Value, json};
use tokio_postgres::{Client, NoTls, Row, types::ToSql};

/// Versions of the schema, in order; each runs once, in a transaction.
const MIGRATIONS: &[&str] = &[include_str!("schema.sql")];

pub const STATUSES: &[&str] = &[
    "open",
    "investigating",
    "fixing",
    "waiting",
    "resolved",
    "dismissed",
];
pub const CLOSED: &[&str] = &["resolved", "dismissed"];
pub const SEVERITIES: &[&str] = &["info", "warning", "critical"];
pub const SOURCES: &[&str] = &["alert", "daily-check", "owner", "agent"];
pub const KINDS: &[&str] = &["observation", "command", "action", "approval", "note"];
pub const APPROVERS: &[&str] = &["allow-list", "decision-model", "owner", "none"];
pub const OUTCOMES: &[&str] = &["ok", "failed", "denied", "pending"];

pub fn one_of(field: &str, value: &str, allowed: &[&str]) -> Result<()> {
    if !allowed.contains(&value) {
        bail!(
            "{field} must be one of {}, not {value:?}",
            allowed.join(", ")
        );
    }
    Ok(())
}

pub async fn connect(dsn: &str) -> Result<Client> {
    let (client, connection) = tokio_postgres::connect(dsn, NoTls)
        .await
        .with_context(|| "can't reach the incidents database")?;
    tokio::spawn(async move {
        if let Err(e) = connection.await {
            eprintln!("incidents: database connection: {e}");
        }
    });
    Ok(client)
}

/// Bring the schema up to date; let `readers` (Grafana, the Telegram bridge) read it, and `writer` (the hosts tool, which records the
/// commands it runs) add steps to open incidents, each when that role exists.
pub async fn migrate(client: &mut Client, readers: &[String], writer: Option<&str>) -> Result<()> {
    client
        .batch_execute("CREATE TABLE IF NOT EXISTS schema_version (version integer PRIMARY KEY)")
        .await?;
    let done: i32 = client
        .query_one("SELECT coalesce(max(version), 0) FROM schema_version", &[])
        .await?
        .get(0);
    for (i, sql) in MIGRATIONS.iter().enumerate().skip(done as usize) {
        let version = i as i32 + 1;
        let tx = client.transaction().await?;
        tx.batch_execute(sql)
            .await
            .with_context(|| format!("schema version {version}"))?;
        tx.execute("INSERT INTO schema_version VALUES ($1)", &[&version])
            .await?;
        tx.commit().await?;
    }
    let read =
        "GRANT USAGE ON SCHEMA public TO {role}; GRANT SELECT ON incidents, steps TO {role};";
    let mut grants: Vec<(Option<&str>, &str)> =
        readers.iter().map(|r| (Some(r.as_str()), read)).collect();
    grants.extend([
        (
            writer,
            "GRANT USAGE ON SCHEMA public TO {role}; GRANT SELECT, UPDATE (updated_at) ON incidents TO {role}; \
             GRANT INSERT ON steps TO {role}; GRANT USAGE ON SEQUENCE steps_id_seq TO {role};",
        ),
    ]);
    for (role, sql) in grants {
        let Some(role) = role else { continue };
        let exists = client
            .query_opt("SELECT 1 FROM pg_roles WHERE rolname = $1", &[&role])
            .await?
            .is_some();
        if exists {
            let quoted = format!("\"{}\"", role.replace('"', "\"\""));
            client
                .batch_execute(&sql.replace("{role}", &quoted))
                .await?;
        }
    }
    Ok(())
}

const INCIDENT_COLUMNS: &str = "id, opened_at, updated_at, closed_at, status, severity, source, title, host, service, \
     symptom, diagnosis, resolution, pr_url, alert_fingerprint, conversation_id, memory_id";

fn incident(row: &Row) -> Value {
    let mut map = Map::new();
    for (i, column) in row.columns().iter().enumerate() {
        let value = match column.type_().name() {
            "int8" => row
                .get::<_, Option<i64>>(i)
                .map_or(Value::Null, Value::from),
            "timestamptz" => row
                .get::<_, Option<chrono::DateTime<chrono::Utc>>>(i)
                .map_or(Value::Null, |t| {
                    Value::from(t.to_rfc3339_opts(chrono::SecondsFormat::Secs, true))
                }),
            _ => row
                .get::<_, Option<String>>(i)
                .map_or(Value::Null, Value::from),
        };
        // Leave out what's empty, so answers stay short.
        if !(value.is_null() || value.as_str() == Some("")) {
            map.insert(column.name().to_string(), value);
        }
    }
    Value::Object(map)
}

pub struct NewIncident<'a> {
    pub title: &'a str,
    pub source: &'a str,
    pub severity: &'a str,
    pub host: Option<&'a str>,
    pub service: Option<&'a str>,
    pub symptom: &'a str,
    pub alert_fingerprint: Option<&'a str>,
    pub conversation_id: Option<&'a str>,
}

/// A new incident, or the open one this alert already has (`existing: true`). Atomic: two calls for one alert at the
/// same moment (Alertmanager can send it twice) get the same incident.
pub async fn open(client: &Client, new: &NewIncident<'_>) -> Result<Value> {
    let sql = format!(
        "INSERT INTO incidents (title, source, severity, host, service, symptom, alert_fingerprint, conversation_id) \
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8) \
         ON CONFLICT (alert_fingerprint) WHERE closed_at IS NULL AND alert_fingerprint IS NOT NULL DO NOTHING \
         RETURNING {INCIDENT_COLUMNS}"
    );
    let inserted = client
        .query_opt(
            &sql,
            &[
                &new.title,
                &new.source,
                &new.severity,
                &new.host,
                &new.service,
                &new.symptom,
                &new.alert_fingerprint,
                &new.conversation_id,
            ],
        )
        .await?;
    if let Some(row) = inserted {
        return Ok(json!({ "existing": false, "incident": incident(&row) }));
    }
    let sql = format!(
        "SELECT {INCIDENT_COLUMNS} FROM incidents WHERE alert_fingerprint = $1 AND closed_at IS NULL"
    );
    let row = client.query_one(&sql, &[&new.alert_fingerprint]).await?;
    Ok(json!({ "existing": true, "incident": incident(&row) }))
}

/// Set the given fields; `None` leaves a field as it is. Closing goes through `close`.
pub async fn update(client: &Client, id: i64, fields: &[(&str, Option<&str>)]) -> Result<Value> {
    let mut sets = vec!["updated_at = now()".to_string()];
    let mut params: Vec<&(dyn ToSql + Sync)> = vec![&id];
    for (column, value) in fields {
        if let Some(value) = value {
            params.push(value);
            sets.push(format!("{column} = ${}", params.len()));
        }
    }
    let sql = format!(
        "UPDATE incidents SET {} WHERE id = $1 AND closed_at IS NULL RETURNING {INCIDENT_COLUMNS}",
        sets.join(", ")
    );
    match client.query_opt(&sql, &params).await? {
        Some(row) => Ok(incident(&row)),
        None => bail!("no open incident #{id} (closed incidents can't change; open a new one)"),
    }
}

pub async fn close(client: &Client, id: i64, status: &str, resolution: &str) -> Result<Value> {
    let sql = format!(
        "UPDATE incidents SET status = $2, resolution = $3, closed_at = now(), updated_at = now() \
         WHERE id = $1 AND closed_at IS NULL RETURNING {INCIDENT_COLUMNS}"
    );
    match client.query_opt(&sql, &[&id, &status, &resolution]).await? {
        Some(row) => Ok(incident(&row)),
        None => bail!("no open incident #{id}"),
    }
}

pub async fn set_memory(client: &Client, id: i64, memory_id: i64) -> Result<()> {
    client
        .execute(
            "UPDATE incidents SET memory_id = $2 WHERE id = $1",
            &[&id, &memory_id],
        )
        .await?;
    Ok(())
}

pub struct NewStep<'a> {
    pub incident_id: i64,
    pub kind: &'a str,
    pub summary: &'a str,
    pub host: Option<&'a str>,
    pub target: Option<&'a str>,
    pub command: Option<&'a str>,
    pub approved_by: Option<&'a str>,
    pub outcome: Option<&'a str>,
}

pub async fn add_step(client: &Client, step: &NewStep<'_>) -> Result<Value> {
    let open = client
        .query_opt(
            "SELECT 1 FROM incidents WHERE id = $1 AND closed_at IS NULL",
            &[&step.incident_id],
        )
        .await?;
    if open.is_none() {
        bail!("no open incident #{}", step.incident_id);
    }
    let row = client
        .query_one(
            "INSERT INTO steps (incident_id, kind, summary, host, target, command, approved_by, outcome) \
             VALUES ($1, $2, $3, $4, $5, $6, $7, $8) RETURNING id, at, kind, summary, host, target, command, \
             approved_by, outcome",
            &[
                &step.incident_id,
                &step.kind,
                &step.summary,
                &step.host,
                &step.target,
                &step.command,
                &step.approved_by,
                &step.outcome,
            ],
        )
        .await?;
    client
        .execute(
            "UPDATE incidents SET updated_at = now() WHERE id = $1",
            &[&step.incident_id],
        )
        .await?;
    Ok(incident(&row))
}

pub async fn get(client: &Client, id: i64) -> Result<Value> {
    let sql = format!("SELECT {INCIDENT_COLUMNS} FROM incidents WHERE id = $1");
    let Some(row) = client.query_opt(&sql, &[&id]).await? else {
        bail!("no incident #{id}");
    };
    let steps = client
        .query(
            "SELECT id, at, kind, summary, host, target, command, approved_by, outcome FROM steps \
             WHERE incident_id = $1 ORDER BY at, id",
            &[&id],
        )
        .await?;
    let mut value = incident(&row);
    value["steps"] = Value::Array(steps.iter().map(incident).collect());
    Ok(value)
}

pub struct ListFilter<'a> {
    /// "open" (every status not closed), "closed", or one status.
    pub status: &'a str,
    pub host: Option<&'a str>,
    pub service: Option<&'a str>,
    pub days: i32,
    pub limit: i64,
}

pub async fn list(client: &Client, filter: &ListFilter<'_>) -> Result<Value> {
    let status_clause = match filter.status {
        "open" => "closed_at IS NULL".to_string(),
        "closed" => "closed_at IS NOT NULL".to_string(),
        "any" => "true".to_string(),
        other => {
            one_of("status", other, STATUSES)?;
            format!("status = '{other}'")
        }
    };
    let sql = format!(
        "SELECT id, opened_at, closed_at, status, severity, source, title, host, service, pr_url FROM incidents \
         WHERE {status_clause} AND ($1::text IS NULL OR host = $1) AND ($2::text IS NULL OR service = $2) \
         AND opened_at > now() - make_interval(days => $3) ORDER BY opened_at DESC LIMIT $4"
    );
    let rows = client
        .query(
            &sql,
            &[&filter.host, &filter.service, &filter.days, &filter.limit],
        )
        .await?;
    Ok(json!({ "incidents": rows.iter().map(incident).collect::<Vec<_>>() }))
}

/// Full-text search over titles, hosts, services, symptoms, diagnoses and resolutions, best match first.
pub async fn search(client: &Client, query: &str, limit: i64) -> Result<Value> {
    let rows = client
        .query(
            "SELECT id, opened_at, closed_at, status, title, host, service, diagnosis, resolution, pr_url \
             FROM incidents, websearch_to_tsquery('english', $1) q WHERE search @@ q \
             ORDER BY ts_rank(search, q) DESC, opened_at DESC LIMIT $2",
            &[&query, &limit],
        )
        .await?;
    Ok(json!({ "incidents": rows.iter().map(incident).collect::<Vec<_>>() }))
}
