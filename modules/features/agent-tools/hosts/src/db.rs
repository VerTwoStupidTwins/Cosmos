//! The hosts tool's database (approvals and the record of commands), and its steps in the incident log.

use anyhow::{Context, Result};
use serde_json::{Value, json};
use tokio_postgres::{Client, NoTls};

const MIGRATIONS: &[&str] = &[include_str!("schema.sql")];

pub async fn connect(dsn: &str) -> Result<Client> {
    let (client, connection) = tokio_postgres::connect(dsn, NoTls)
        .await
        .with_context(|| format!("can't reach {dsn}"))?;
    tokio::spawn(async move {
        if let Err(e) = connection.await {
            eprintln!("hosts: database connection: {e}");
        }
    });
    Ok(client)
}

fn quote(role: &str) -> String {
    format!("\"{}\"", role.replace('"', "\"\""))
}

/// Bring the schema up to date; let `reader` (Grafana) read it and each approver (the owner's login) decide.
pub async fn migrate(
    client: &mut Client,
    reader: Option<&str>,
    approvers: &[String],
) -> Result<()> {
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
    let exists = async |role: &str| -> Result<bool> {
        Ok(client
            .query_opt("SELECT 1 FROM pg_roles WHERE rolname = $1", &[&role])
            .await?
            .is_some())
    };
    if let Some(role) = reader
        && exists(role).await?
    {
        let role = quote(role);
        client
            .batch_execute(&format!(
                "GRANT USAGE ON SCHEMA public TO {role}; GRANT SELECT ON approvals, commands TO {role};"
            ))
            .await?;
    }
    for role in approvers {
        if exists(role).await? {
            let role = quote(role);
            client
                .batch_execute(&format!(
                    "GRANT USAGE ON SCHEMA public TO {role}; GRANT SELECT ON approvals TO {role}; \
                     GRANT EXECUTE ON FUNCTION decide(bigint, boolean) TO {role};"
                ))
                .await?;
        }
    }
    Ok(())
}

pub struct Command<'a> {
    pub host: &'a str,
    pub kind: &'a str,
    pub command: &'a str,
    pub unit: Option<&'a str>,
    pub why: Option<&'a str>,
    pub incident_id: Option<i64>,
    pub approved_by: &'a str,
    pub approval_id: Option<i64>,
}

/// What ran, from the host's answer.
pub async fn record(client: &Client, c: &Command<'_>, answer: &Value) -> Result<()> {
    let ok = answer["ok"].as_bool().unwrap_or(false);
    let exit = answer["exit"].as_i64().map(|e| e as i32);
    let error = answer["error"].as_str();
    let bytes = answer["output"].as_str().map(|o| o.len() as i32);
    client
        .execute(
            "INSERT INTO commands (host, kind, command, unit, why, incident_id, approved_by, approval_id, ok, \
             exit_code, error, output_bytes) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)",
            &[
                &c.host,
                &c.kind,
                &c.command,
                &c.unit,
                &c.why,
                &c.incident_id,
                &c.approved_by,
                &c.approval_id,
                &ok,
                &exit,
                &error,
                &bytes,
            ],
        )
        .await?;
    Ok(())
}

/// The decision model's fixes of this unit in the last day.
pub async fn solo_fixes(client: &Client, host: &str, unit: &str) -> Result<i64> {
    Ok(client
        .query_one(
            "SELECT count(*) FROM commands WHERE kind = 'fix' AND approved_by = 'decision-model' AND host = $1 \
             AND unit = $2 AND at > now() - interval '24 hours'",
            &[&host, &unit],
        )
        .await?
        .get(0))
}

pub struct Ask<'a> {
    pub host: &'a str,
    pub kind: &'a str,
    pub request: &'a Value,
    pub command: &'a str,
    pub why: &'a str,
    pub incident_id: Option<i64>,
    pub decision: &'a str,
}

pub async fn ask(client: &Client, a: &Ask<'_>) -> Result<i64> {
    Ok(client
        .query_one(
            "INSERT INTO approvals (host, kind, request, command, why, incident_id, decision) \
             VALUES ($1, $2, $3, $4, $5, $6, $7) RETURNING id",
            &[
                &a.host,
                &a.kind,
                a.request,
                &a.command,
                &a.why,
                &a.incident_id,
                &a.decision,
            ],
        )
        .await?
        .get(0))
}

const APPROVAL: &str = "id, to_char(asked_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS asked_at, host, \
     kind, request, command, why, incident_id, decision, status, \
     to_char(decided_at AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"') AS decided_at, decided_by, result";

fn approval(row: &tokio_postgres::Row) -> Value {
    let mut v = json!({
        "id": row.get::<_, i64>("id"),
        "asked_at": row.get::<_, String>("asked_at"),
        "host": row.get::<_, String>("host"),
        "kind": row.get::<_, String>("kind"),
        "command": row.get::<_, String>("command"),
        "why": row.get::<_, String>("why"),
        "status": row.get::<_, String>("status"),
        "request": row.get::<_, Value>("request"),
    });
    for name in ["decision", "decided_at", "decided_by"] {
        if let Some(value) = row.get::<_, Option<String>>(name) {
            v[name] = json!(value);
        }
    }
    if let Some(id) = row.get::<_, Option<i64>>("incident_id") {
        v["incident_id"] = json!(id);
    }
    if let Some(result) = row.get::<_, Option<Value>>("result") {
        v["result"] = result;
    }
    v
}

/// Requests a day old that nobody answered lapse: an old approval would act on a host that has moved on.
pub async fn expire(client: &Client) -> Result<()> {
    client
        .execute("UPDATE approvals SET status = 'expired' WHERE status = 'pending' AND asked_at < now() - interval '24 hours'", &[])
        .await?;
    Ok(())
}

pub async fn get(client: &Client, id: i64) -> Result<Option<Value>> {
    let sql = format!("SELECT {APPROVAL} FROM approvals WHERE id = $1");
    Ok(client.query_opt(&sql, &[&id]).await?.as_ref().map(approval))
}

/// Requests still waiting, and those decided in the last day.
pub async fn recent(client: &Client) -> Result<Value> {
    let sql = format!(
        "SELECT {APPROVAL} FROM approvals WHERE status IN ('pending', 'approved', 'running') \
         OR asked_at > now() - interval '24 hours' ORDER BY id DESC LIMIT 30"
    );
    Ok(Value::Array(
        client
            .query(&sql, &[])
            .await?
            .iter()
            .map(approval)
            .collect(),
    ))
}

/// Takes an approved request to carry out: only one caller gets it.
pub async fn take(client: &Client, id: i64) -> Result<bool> {
    Ok(client
        .execute(
            "UPDATE approvals SET status = 'running' WHERE id = $1 AND status = 'approved'",
            &[&id],
        )
        .await?
        == 1)
}

pub async fn finish(client: &Client, id: i64, result: &Value) -> Result<()> {
    client
        .execute(
            "UPDATE approvals SET status = 'done', result = $2 WHERE id = $1",
            &[&id, result],
        )
        .await?;
    Ok(())
}

pub struct Step<'a> {
    pub incident_id: i64,
    pub kind: &'a str,
    pub summary: &'a str,
    pub host: &'a str,
    pub target: Option<&'a str>,
    pub command: &'a str,
    pub approved_by: &'a str,
    pub outcome: &'a str,
}

/// A step in the incident, if it's open: the record there doesn't depend on the agent remembering to write it.
pub async fn step(incidents: &Client, s: &Step<'_>) -> Result<()> {
    let added = incidents
        .execute(
            "INSERT INTO steps (incident_id, kind, summary, host, target, command, approved_by, outcome) \
             SELECT $1, $2, $3, $4, $5, $6, $7, $8 FROM incidents WHERE id = $1 AND closed_at IS NULL",
            &[&s.incident_id, &s.kind, &s.summary, &s.host, &s.target, &s.command, &s.approved_by, &s.outcome],
        )
        .await?;
    if added == 1 {
        incidents
            .execute(
                "UPDATE incidents SET updated_at = now() WHERE id = $1",
                &[&s.incident_id],
            )
            .await?;
    }
    Ok(())
}
