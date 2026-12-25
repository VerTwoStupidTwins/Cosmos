//! The search index: every chunk of every source in PostgreSQL, its vector co-located with the text it came from —
//! truth and index can't drift apart, and one SQL surface spans both. Meaning is pgvector (`embedding <=>`); keywords
//! are the `tsv` column (tsvector replaces Qdrant's BM25-sparse; nabu's reranker does the final ranking). The two legs
//! are searched apart and fused by rank (RRF), as before.

use anyhow::{Context as _, Result, bail};
use serde_json::Value;
use tokio::sync::Mutex;
use tokio_postgres::types::ToSql;
use tokio_postgres::{Client, NoTls, Row};

use crate::store::Point;

const SOURCE: &str = "memory-point";

/// RRF's constant, as Qdrant's fusion used.
const RRF_K: f64 = 60.0;

fn uri(id: i64) -> String {
    format!("memory://point/{id}")
}

fn point_of(uri: &str) -> Option<i64> {
    uri.strip_prefix("memory://point/")?.parse().ok()
}

/// Bind the Rust string as text so PostgreSQL handles the conversion to pgvector.
fn vector_text(v: &[f32]) -> String {
    format!("[{}]", v.iter().map(|x| x.to_string()).collect::<Vec<_>>().join(","))
}

fn parse_vector(text: &str) -> Result<Vec<f32>> {
    text.trim()
        .trim_start_matches('[')
        .trim_end_matches(']')
        .split(',')
        .filter(|s| !s.trim().is_empty())
        .map(|s| s.trim().parse::<f32>().context("a malformed vector in the index"))
        .collect()
}

// ---- the filter, as SQL

/// A value as a SQL literal. The filter's values are the tools' own arguments (kind names, statuses, room labels),
/// quoted here so one SQL string can carry them; strings have their single quotes doubled.
fn sql_val(v: &Value) -> String {
    match v {
        Value::String(s) => format!("'{}'", s.replace('\'', "''")),
        other => other.to_string(),
    }
}

/// One filter clause as a condition over the chunks' meta. The point's attributes (type, kind, status, room, core)
/// travel with each chunk in its meta; `at` is compared as a number.
fn cond(c: &Value) -> Result<String> {
    let Some(key) = c["key"].as_str() else { bail!("a filter clause without a key: {c}") };
    let col = if key == "at" { "(meta->>'at')::bigint".to_string() } else { format!("meta->>'{key}'") };
    if let Some(any) = c["match"]["any"].as_array() {
        return Ok(format!("{col} IN ({})", any.iter().map(sql_val).collect::<Vec<_>>().join(", ")));
    }
    if !c["match"]["value"].is_null() {
        return Ok(format!("{col} = {}", sql_val(&c["match"]["value"])));
    }
    for op in ["gte", "gt", "lte", "lt"] {
        if let Some(bound) = c["range"].get(op) {
            let sym = match op { "gte" => ">=", "gt" => ">", "lte" => "<=", _ => "<" };
            return Ok(format!("{col} {sym} {}", sql_val(bound)));
        }
    }
    bail!("unsupported filter clause: {c}")
}

/// A clause list as conditions; a nested `must` group becomes one conjunction, and inside `must_not` it is negated.
fn group(clauses: &[Value], negate: bool) -> Result<String> {
    let parts: Vec<String> = clauses
        .iter()
        .map(|c| match c.get("must").and_then(Value::as_array) {
            Some(inner) => group(inner, false),
            None => cond(c),
        })
        .collect::<Result<_>>()?;
    let joined = parts.join(" AND ");
    Ok(if negate { format!("NOT ({joined})") } else { joined })
}

/// The whole filter as one `AND`ed condition string, empty when there is nothing to filter on.
fn conditions(filter: &Value) -> Result<String> {
    let mut parts: Vec<String> = Vec::new();
    if let Some(must) = filter["must"].as_array() {
        parts.push(group(must, false)?);
    }
    if let Some(must_not) = filter["must_not"].as_array() {
        for c in must_not {
            parts.push(match c.get("must").and_then(Value::as_array) {
                Some(inner) => group(inner, true)?,
                None => format!("NOT {}", cond(c)?),
            });
        }
    }
    if parts.is_empty() { Ok(String::new()) } else { Ok(format!(" AND {}", parts.join(" AND "))) }
}

// ---- the index

pub struct Index {
    /// Its own connection: a write holds a transaction on it while searches read through it, and a tokio-postgres
    /// connection serves one statement at a time — so access is mutexed rather than shared.
    db: Mutex<Client>,
    /// The embedding model that built the current vectors; recorded on every row it writes.
    model: String,
}

impl Index {
    pub async fn connect(dsn: &str, model: String) -> Result<Self> {
        let (db, connection) = tokio_postgres::connect(dsn, NoTls)
            .await
            .with_context(|| format!("connecting to the memory database at {dsn}"))?;
        tokio::spawn(async move {
            if let Err(e) = connection.await {
                eprintln!("memory: postgres connection lost: {e}");
            }
        });
        Ok(Self { db: Mutex::new(db), model })
    }

    /// Makes the index fit vectors of `dims` from `model`, once per process before any search or write. Returns true
    /// when the index was rebuilt for them — empty now, so everything is indexed again from truth.
    pub async fn ensure(&self, model: &str, dims: usize) -> Result<bool> {
        let db = self.db.lock().await;
        let current: Option<(String, i32)> = db
            .query_opt("SELECT model, dims FROM knowledge.index_meta WHERE id", &[])
            .await?
            .map(|r| (r.get(0), r.get(1)));
        if current.as_ref().is_some_and(|(m, d)| m == model && *d == dims as i32) {
            return Ok(false);
        }
        match &current {
            Some((m, d)) => eprintln!("memory: the index was built for {m} at {d} dimensions; rebuilding it for {model} at {dims}"),
            None => eprintln!("memory: building the index for {model} at {dims} dimensions"),
        }
        db.execute("DROP INDEX IF EXISTS chunks_embedding_hnsw", &[]).await?;
        db.execute(&format!("ALTER TABLE knowledge.chunks ALTER COLUMN embedding TYPE vector({dims})"), &[])
            .await?;
        db.execute("DELETE FROM knowledge.chunks", &[]).await?;
        db.execute(
            "INSERT INTO knowledge.index_meta (id, model, dims, updated) VALUES (TRUE, $1, $2, now()) \
             ON CONFLICT (id) DO UPDATE SET model = EXCLUDED.model, dims = EXCLUDED.dims, updated = now()",
            &[&model.to_string(), &(dims as i32)],
        )
        .await?;
        db.execute("CREATE INDEX chunks_embedding_hnsw ON knowledge.chunks USING hnsw (embedding vector_cosine_ops)", &[])
            .await?;
        Ok(true)
    }

    /// Stores one chunk per point, replacing whatever that point had: the envelope describes where the chunk came
    /// from, the vector sits beside the text it was made from, and the keyword index is generated with them.
    pub async fn upsert(&self, points: &[(&Point, Vec<f32>)]) -> Result<()> {
        if points.is_empty() {
            return Ok(());
        }
        let mut db = self.db.lock().await;
        let tx = db.transaction().await?;
        let uris: Vec<String> = points.iter().map(|(p, _)| uri(p.id)).collect();
        tx.execute("DELETE FROM knowledge.chunks WHERE source_type = $1 AND uri = ANY($2)", &[&SOURCE, &uris]).await?;
        for (p, dense) in points {
            let meta = serde_json::json!({
                "type": p.kind_of, "kind": p.kind, "status": p.status, "core": p.core, "room": p.room, "at": p.created_at(),
            });
            let u = uri(p.id);
            let v = vector_text(dense);
            let params: Vec<&(dyn ToSql + Sync)> = vec![&SOURCE, &u, &p.content, &p.tags, &meta, &v, &self.model];
            tx.execute(
                "INSERT INTO knowledge.chunks (source_type, uri, content, tags, meta, embedding, model) \
                 VALUES ($1, $2, $3, $4, $5, $6::text::vector, $7)",
                &params,
            )
            .await?;
        }
        tx.commit().await?;
        Ok(())
    }

    pub async fn delete(&self, ids: &[i64]) -> Result<()> {
        if ids.is_empty() {
            return Ok(());
        }
        let db = self.db.lock().await;
        let uris: Vec<String> = ids.iter().map(|id| uri(*id)).collect();
        db.execute("DELETE FROM knowledge.chunks WHERE source_type = $1 AND uri = ANY($2)", &[&SOURCE, &uris])
            .await?;
        Ok(())
    }

    /// The nearest points by meaning to a vector, as (uri, cosine similarity).
    async fn nearest(&self, dense: &[f32], filter: &Value, limit: usize) -> Result<Vec<(String, f64)>> {
        let sql = format!(
            "SELECT uri, 1 - (embedding <=> $1::text::vector) AS score \
             FROM knowledge.chunks WHERE source_type = $2 AND embedding IS NOT NULL{conds} \
             ORDER BY embedding <=> $1::text::vector LIMIT {limit}",
            conds = conditions(filter)?
        );
        let rows: Vec<Row> = { let db = self.db.lock().await; db.query(&sql, &[&vector_text(dense), &SOURCE]).await? };
        Ok(rows.iter().map(|r| (r.get(0), r.get(1))).collect())
    }

    pub async fn similar(&self, dense: &[f32], filter: &Value, limit: usize) -> Result<Vec<(i64, f64)>> {
        Ok(self
            .nearest(dense, filter, limit)
            .await?
            .into_iter()
            .filter_map(|(u, s)| point_of(&u).map(|id| (id, s)))
            .collect())
    }

    /// The nearest points by meaning to a stored point. A point that isn't indexed yet has no neighbours.
    pub async fn near_point(&self, id: i64, filter: &Value, limit: usize) -> Result<Vec<(i64, f64)>> {
        let own: Option<String> = {
            let db = self.db.lock().await;
            db.query_opt("SELECT embedding::text FROM knowledge.chunks WHERE source_type = $1 AND uri = $2", &[&SOURCE, &uri(id)])
                .await?
                .map(|r| r.get(0))
        };
        match own {
            Some(v) => self.similar(&parse_vector(&v)?, filter, limit).await,
            None => Ok(vec![]),
        }
    }

    /// Meaning and keywords searched apart and fused by rank (RRF), best first. A query without keyword terms is
    /// meaning-only; one whose terms match nothing falls back to meaning alone, as the fusion does.
    pub async fn hybrid(&self, dense: &[f32], text: &str, filter: &Value, limit: usize) -> Result<Vec<i64>> {
        // RRF over the two legs: each leg's rank contributes 1/(k + rank); a chunk found by both counts twice.
        let mut fused: Vec<(String, f64)> = Vec::new();
        let mut add = |list: Vec<String>| {
            for (rank, uri) in list.into_iter().enumerate() {
                match fused.iter_mut().find(|(u, _)| *u == uri) {
                    Some((_, s)) => *s += 1.0 / (RRF_K + rank as f64 + 1.0),
                    None => fused.push((uri, 1.0 / (RRF_K + rank as f64 + 1.0))),
                }
            }
        };
        add(self.nearest(dense, filter, limit).await?.into_iter().map(|(u, _)| u).collect());
        let sql = format!(
            "SELECT uri FROM knowledge.chunks \
             WHERE source_type = $1 AND tsv @@ websearch_to_tsquery('english', $2){conds} \
             ORDER BY ts_rank(tsv, websearch_to_tsquery('english', $2)) DESC LIMIT {limit}",
            conds = conditions(filter)?
        );
        let rows: Vec<Row> = { let db = self.db.lock().await; db.query(&sql, &[&SOURCE, &text]).await? };
        add(rows.iter().map(|r| r.get(0)).collect());
        fused.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
        Ok(fused.into_iter().filter_map(|(u, _)| point_of(&u)).collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn filters_become_sql() {
        let f = json!({
            "must": [{ "key": "type", "match": { "any": ["item", "topic"] } }],
            "must_not": [{ "must": [
                { "key": "room", "match": { "value": "chat:x" } },
                { "key": "at", "range": { "gte": 1700000000 } },
            ] }],
        });
        let w = conditions(&f).unwrap();
        assert!(w.contains("meta->>'type' IN ('item', 'topic')"), "{w}");
        assert!(w.contains("NOT (meta->>'room' = 'chat:x' AND (meta->>'at')::bigint >= 1700000000)"), "{w}");
    }

    #[test]
    fn no_filter_is_no_condition() {
        assert_eq!(conditions(&Value::Null).unwrap(), "");
    }
}