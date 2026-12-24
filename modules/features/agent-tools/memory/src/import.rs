//! The one-time move off the service's SQLite file: points, changes and consolidation marks carry over with their ids,
//! so items keep their numbers and announced changes keep theirs. The old Qdrant collection doesn't migrate — the
//! index starts empty and is rebuilt from these rows, as it always is from truth. Runs on every start, does its work
//! once, and skips a file that isn't there.

use std::path::Path;

use anyhow::{Context as _, Result};
use rusqlite::types::Value as Sql;
use rusqlite::Connection;
use serde_json::Value;

use crate::store::Store;

/// A value staged for the INSERT built below: everything is written as a SQL literal, so no parameter plumbing and
/// one statement per row (the import runs once).
enum V {
    Null,
    Str(String),
    Bool(bool),
    Int(i64),
    Json(Value),
    Ints(Vec<i64>),
    Strings(Vec<String>),
}

impl V {
    fn sql(&self) -> String {
        match self {
            V::Null => "NULL".into(),
            V::Str(s) => format!("'{}'", s.replace('\'', "''")),
            V::Bool(b) => b.to_string(),
            V::Int(i) => i.to_string(),
            V::Json(v) => format!("'{}'::jsonb", v.to_string().replace('\'', "''")),
            V::Ints(xs) if xs.is_empty() => "'{}'::bigint[]".into(),
            V::Ints(xs) => format!("ARRAY[{}]::bigint[]", xs.iter().map(|x| x.to_string()).collect::<Vec<_>>().join(", ")),
            V::Strings(xs) if xs.is_empty() => "'{}'::text[]".into(),
            V::Strings(xs) => format!(
                "ARRAY[{}]::text[]",
                xs.iter().map(|s| format!("'{}'", s.replace('\'', "''"))).collect::<Vec<_>>().join(", ")
            ),
        }
    }
}

fn pragma_cols(db: &Connection, table: &str) -> Result<Vec<String>> {
    let mut stmt = db.prepare(&format!("PRAGMA table_info({table})"))?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(1))?;
    rows.collect::<Result<_, _>>().map_err(Into::into)
}

fn json_or(value: &str) -> Value {
    serde_json::from_str(value).unwrap_or(Value::Null)
}

/// One SQLite cell as the literal PostgreSQL wants. Cells used to be read as strings, which turned every INTEGER
/// into NULL — ids included — because rusqlite won't hand a String over an integer column; taking the storage
/// type instead keeps ids, versions and the 0/1 flags what they are. Booleans were integers here, JSON columns text.
fn cell(column: &str, value: Sql) -> V {
    match value {
        Sql::Null => V::Null,
        Sql::Integer(n) if column == "core" || column == "retracted" => V::Bool(n != 0),
        Sql::Integer(n) => V::Int(n),
        Sql::Real(f) => V::Int(f.round() as i64),
        Sql::Blob(bytes) => V::Str(String::from_utf8_lossy(&bytes).into_owned()),
        Sql::Text(s) => match column {
            "core" | "retracted" => V::Bool(s != "0"),
            "links" => V::Ints(serde_json::from_str::<Vec<i64>>(&s).unwrap_or_default()),
            "tags" => V::Strings(serde_json::from_str::<Vec<String>>(&s).unwrap_or_default()),
            "before" | "after" => V::Json(json_or(&s)),
            _ => V::Str(s),
        },
    }
}

pub async fn from_sqlite(store: &mut Store, path: &Path) -> Result<()> {
    if !path.exists() {
        eprintln!("memory: no {} to take over from", path.display());
        return Ok(());
    }
    let held: i64 = store.client().query_one("SELECT count(*) FROM memory.points", &[]).await?.get(0);
    if held > 0 {
        return Ok(()); // already moved in; the file is left where it is
    }

    let sqlite = Connection::open(path).with_context(|| format!("opening {}", path.display()))?;
    // The `?`es are resolved here, not inside the filter closures below — a closure can't use them.
    let point_have = pragma_cols(&sqlite, "points")?;
    let change_have = pragma_cols(&sqlite, "changes")?;
    let point_cols: Vec<String> = ["id", "type", "kind", "status", "core", "retracted", "content", "room", "source_event", "links", "tags", "created", "updated", "version", "indexed"]
        .iter()
        .filter(|c| point_have.contains(&(*c).to_string()))
        .map(|c| c.to_string())
        .collect();
    let change_cols: Vec<String> = ["id", "item", "action", "before", "after", "origin", "at", "undoes", "undone_by", "notice"]
        .iter()
        .filter(|c| change_have.contains(&(*c).to_string()))
        .map(|c| c.to_string())
        .collect();

    let tx = store.transaction().await?;

    // ---- points: every column the file has that PostgreSQL wants, with its id
    let mut points = 0;
    {
        let select = point_cols.iter().map(|c| format!("\"{c}\"")).collect::<Vec<_>>().join(", ");
        let mut stmt = sqlite.prepare(&format!("SELECT {select} FROM points ORDER BY id"))?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let mut values: Vec<V> = Vec::new();
            for (i, c) in point_cols.iter().enumerate() {
                values.push(cell(c, row.get::<_, Sql>(i)?));
            }
            let cols = point_cols.iter().map(|c| format!("\"{c}\"")).collect::<Vec<_>>().join(", ");
            let vals = values.iter().map(|v| v.sql()).collect::<Vec<_>>().join(", ");
            tx.execute(&format!("INSERT INTO memory.points ({cols}) OVERRIDING SYSTEM VALUE VALUES ({vals})"), &[]).await?;
            points += 1;
        }
    }

    // ---- changes: rows first, then the two self-references once every change exists to point at
    let mut changes = 0;
    let mut links: Vec<(i64, Option<i64>, Option<i64>)> = Vec::new(); // (id, undoes, undone_by)
    {
        // undoes and undone_by stay out of the INSERT: a change can point at one that comes after it —
        // undone_by always does — and the foreign keys to this table only hold once every row exists.
        let insert_cols: Vec<String> = change_cols.iter().filter(|c| *c != "undoes" && *c != "undone_by").cloned().collect();
        let select = change_cols.iter().map(|c| format!("\"{c}\"")).collect::<Vec<_>>().join(", ");
        let cols = insert_cols.iter().map(|c| format!("\"{c}\"")).collect::<Vec<_>>().join(", ");
        let mut stmt = sqlite.prepare(&format!("SELECT {select} FROM changes ORDER BY id"))?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let mut values: Vec<V> = Vec::new();
            let mut id = 0;
            let mut undoes = None;
            let mut undone_by = None;
            for (i, c) in change_cols.iter().enumerate() {
                let v = cell(c, row.get::<_, Sql>(i)?);
                match c.as_str() {
                    "id" => {
                        if let V::Int(n) = v { id = n; }
                        values.push(v); // OVERRIDING SYSTEM VALUE needs the explicit id, so it stays in the INSERT
                    }
                    "undoes" => {
                        if let V::Int(n) = v { undoes = Some(n); }
                    }
                    "undone_by" => {
                        if let V::Int(n) = v { undone_by = Some(n); }
                    }
                    _ => values.push(v),
                }
            }
            let vals = values.iter().map(|v| v.sql()).collect::<Vec<_>>().join(", ");
            tx.execute(&format!("INSERT INTO memory.changes ({cols}) OVERRIDING SYSTEM VALUE VALUES ({vals})"), &[]).await?;
            links.push((id, undoes, undone_by));
            changes += 1;
        }
        for (id, undoes, undone_by) in links {
            let params: &[&(dyn tokio_postgres::types::ToSql + Sync)] = &[&id, &undoes, &undone_by];
            tx.execute("UPDATE memory.changes SET undoes = $2, undone_by = $3 WHERE id = $1", params).await?;
        }
    }

    // ---- consolidation marks, and the sequences past the carried-over ids
    {
        let mut stmt = sqlite.prepare("SELECT room, upto FROM consolidated")?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let (room, upto): (String, i64) = (row.get(0)?, row.get(1)?);
            tx.execute("INSERT INTO memory.consolidated (room, upto) VALUES ($1, $2)", &[&room, &upto]).await?;
        }
    }
    for table in ["memory.points", "memory.changes"] {
        tx.execute(&format!("SELECT setval(pg_get_serial_sequence('{table}', 'id'), (SELECT coalesce(max(id), 1) FROM {table}), true)"), &[]).await?;
    }

    tx.commit().await?;
    eprintln!("memory: took over {points} points and {changes} changes from {}", path.display());
    Ok(())
}