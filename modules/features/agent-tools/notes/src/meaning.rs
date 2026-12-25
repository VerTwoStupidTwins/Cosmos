//! Search by meaning. Each note is cut into sections at its headings, and each section is embedded by nabu's embedding
//! model into the knowledge database beside the memory service's own points, with a tsvector keyword index beside it
//! (as the memory server does). A search runs both legs, fuses them by rank and has the reranker order what comes back.
//!
//! The index holds nothing the vault doesn't, so it can be dropped and rebuilt at any time. Each section carries its
//! note's fingerprint and the embedding model's name; a sync re-embeds the notes whose fingerprint (or model) changed
//! and drops the notes that are gone. `notes index` keeps it in step as the vault changes, and each search syncs first,
//! so a note saved a moment ago is found too.

use crate::library::{Library, clip};
use crate::note::{Note, fingerprint};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap};
use std::sync::OnceLock;
use std::time::Duration;
use tokio_postgres::{Client, NoTls};

/// Sections are cut at headings, then held between these sizes (in characters): a short one joins the next, and a
/// long one is split between paragraphs. About 50 to 600 tokens, small enough for a match to point somewhere.
const MIN_SECTION: usize = 200;
const MAX_SECTION: usize = 2400;

/// How many notes a search embeds before answering; `notes index` does the rest.
const SYNC_DURING_SEARCH: usize = 40;

#[derive(clap::Args, Clone)]
pub struct Config {
    /// The knowledge database's DSN (a libpq connection string); without it, there's no search by meaning.
    #[arg(long)]
    pub database: Option<String>,
    /// The vault's collection in the knowledge database.
    #[arg(long, default_value = "notes")]
    pub collection: String,
    /// The OpenAI-style API with the embedding model and the reranker (nabu's llama-swap).
    #[arg(long, default_value = "http://nabu.netbird.cloud:8080/v1")]
    pub models: String,
    #[arg(long, default_value = "embedding")]
    pub embedding_model: String,
    #[arg(long, default_value = "reranker")]
    pub reranker_model: String,
    /// A folder (relative to the vault) to leave out of the index, such as a plugin's own files; repeatable.
    #[arg(long = "exclude")]
    pub exclude: Vec<String>,
}

pub struct Index {
    /// One connection task serves every query; the mutex serialises access — a transaction borrows the client
    /// exclusively, and the watcher thread and search requests share one Index.
    db: std::sync::Mutex<Client>,
    rt: tokio::runtime::Runtime,
    collection: String,
    models: String,
    embedding: String,
    reranker: String,
    exclude: Vec<String>,
    http: ureq::Agent,
    /// The embedding's dimensions, once the collection is made to fit them.
    dims: OnceLock<usize>,
}

/// What a sync did.
#[derive(Debug, Default)]
pub struct Synced {
    pub embedded: usize,
    pub sections: usize,
    pub dropped: usize,
    /// Notes still to embed, when the sync stopped at its limit.
    pub waiting: usize,
}

impl Index {
    /// None without a database DSN.
    pub fn new(config: &Config) -> Result<Option<Self>> {
        let Some(database) = &config.database else { return Ok(None) };
        // The queries below are sync to callers; this one connection task serves them all. A bare builder leaves
        // tokio's IO and time drivers off, and the PostgreSQL connection over its unix socket then panics inside
        // tokio — "A Tokio 1.x context was found, but IO is disabled" — so enable_all turns both on.
        let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().context("starting the index runtime")?;
        let (db, connection) = rt.block_on(tokio_postgres::connect(database, NoTls))
            .with_context(|| format!("connecting to the knowledge database at {database}"))?;
        rt.spawn(connection);
        Ok(Some(Index {
            db: std::sync::Mutex::new(db),
            rt,
            collection: config.collection.clone(),
            models: config.models.trim_end_matches('/').into(),
            embedding: config.embedding_model.clone(),
            reranker: config.reranker_model.clone(),
            exclude: config.exclude.iter().map(|f| f.trim().trim_matches('/').to_string()).filter(|f| !f.is_empty()).collect(),
            http: ureq::AgentBuilder::new().timeout(Duration::from_secs(120)).build(),
            dims: OnceLock::new(),
        }))
    }

    // ---- nabu's models

    fn post_model(&self, path: &str, body: Value) -> Result<Value> {
        match self.http.post(&format!("{}{path}", self.models)).send_json(body) {
            Ok(response) => Ok(response.into_json()?),
            Err(ureq::Error::Status(code, response)) => {
                bail!("{path} answered {code}: {}", clip(&response.into_string().unwrap_or_default(), 300).0)
            }
            Err(e) => Err(e).with_context(|| format!("can't reach the models at {}", self.models)),
        }
    }

    fn embed(&self, texts: &[String]) -> Result<Vec<Vec<f32>>> {
        let mut vectors = Vec::with_capacity(texts.len());
        for batch in texts.chunks(16) {
            let out = self.post_model("/embeddings", json!({ "model": self.embedding, "input": batch }))?;
            let mut data: Vec<(u64, Vec<f32>)> = out["data"]
                .as_array()
                .context("no embeddings returned")?
                .iter()
                .map(|d| {
                    let v = d["embedding"].as_array().map(|a| a.iter().filter_map(Value::as_f64).map(|x| x as f32).collect());
                    (d["index"].as_u64().unwrap_or(0), v.unwrap_or_default())
                })
                .collect();
            data.sort_by_key(|(i, _)| *i);
            vectors.extend(data.into_iter().map(|(_, v)| v));
        }
        if vectors.len() != texts.len() {
            bail!("asked for {} embeddings, got {}", texts.len(), vectors.len());
        }
        Ok(vectors)
    }

    /// Relevance scores (0 to 1) in the documents' order.
    fn rerank(&self, query: &str, documents: &[String]) -> Result<Vec<f64>> {
        let out = self.post_model("/rerank", json!({ "model": self.reranker, "query": query, "documents": documents }))?;
        let mut scores = vec![0.0; documents.len()];
        for r in out["results"].as_array().context("no rerank results")? {
            if let (Some(i), Some(s)) = (r["index"].as_u64(), r["relevance_score"].as_f64())
                && let Some(slot) = scores.get_mut(i as usize)
            {
                *slot = s;
            }
        }
        Ok(scores)
    }

    // ---- the knowledge database

    /// Ready once the database answers; the memory service's migration made these tables, and its Index::ensure typed
    /// the embedding column — this side only reads and writes chunks.
    fn ensure(&self) -> Result<()> {
        if self.dims.get().is_some() {
            return Ok(());
        }
        let _rows: i64 = {
            let db = self.db.lock().unwrap();
            self.block_on(db.query_one("SELECT count(*) FROM knowledge.chunks", &[]))?.get(0)
        };
        let dims = self.embed(&[query_text("probe")])?.remove(0).len();
        let _ = self.dims.set(dims);
        Ok(())
    }

    fn block_on<T>(&self, f: impl std::future::Future<Output = Result<T, tokio_postgres::Error>>) -> Result<T> {
        self.rt.block_on(f).map_err(Into::into)
    }

    /// Every indexed note: its fingerprint and model.
    fn indexed(&self) -> Result<HashMap<String, Indexed>> {
        let db = self.db.lock().unwrap();
        let rows = self.block_on(
            db.query(
                "SELECT uri, max(fingerprint), max(model) FROM knowledge.chunks WHERE source_type = 'vault-section' GROUP BY uri",
                &[],
            ),
        )?;
        let prefix = format!("vault://{}/", self.collection);
        Ok(rows.into_iter()
            .filter_map(|r| {
                let uri: String = r.get(0);
                Some((uri.strip_prefix(&prefix)?.to_string(), Indexed { fingerprint: r.get(1), model: r.get(2) }))
            })
            .collect())
    }

    /// Drops every chunk of these notes.
    fn delete(&self, uris: &[String]) -> Result<()> {
        for batch in uris.chunks(500) {
            let uris: Vec<String> = batch.to_vec();
            let db = self.db.lock().unwrap();
            self.block_on(db.execute("DELETE FROM knowledge.chunks WHERE source_type = 'vault-section' AND uri = ANY($1)", &[&uris]))?;
        }
        Ok(())
    }

    /// Brings the collection in step with the vault, embedding at most `limit` notes.
    pub fn sync(&self, library: &Library, limit: Option<usize>) -> Result<Synced> {
        self.ensure()?;
        // Notes in an excluded folder count as gone, so excluding one drops what was indexed from it.
        let disk: BTreeMap<String, String> = library
            .notes_under(&library.root)?
            .into_iter()
            .filter(|found| !excluded(&found.rel, &self.exclude))
            .map(|found| (found.rel, found.raw))
            .collect();
        let indexed = self.indexed()?;
        let plan = plan(&disk, &indexed, &self.embedding);
        let mut synced = Synced::default();

        let gone: Vec<String> = plan.drop.iter().map(|path| note_uri(&self.collection, path)).collect();
        self.delete(&gone)?;
        synced.dropped = plan.drop.len();

        const INSERT: &str = "INSERT INTO knowledge.chunks (source_type, uri, title, heading, content, tags, meta, embedding, fingerprint, model) \
                              VALUES ('vault-section', $1, $2, $3, $4, $5, $6, $7::text::vector, $8, $9)";
        let limit = limit.unwrap_or(usize::MAX);
        synced.waiting = plan.embed.len().saturating_sub(limit);
        for path in plan.embed.iter().take(limit) {
            let raw = &disk[path];
            let fingerprint = fingerprint(raw.as_bytes());
            let parts = sections(path, raw);
            // The embedding sees the whole section with its note's title above it.
            let vectors = self.embed(&parts.iter().map(|s| document_text(path, s)).collect::<Vec<_>>())?;
            let folders = folders(path);
            // A note's chunks are replaced in one transaction, so an out-of-date section can't outlive its note.
            // The lock is what makes that exclusive: a transaction borrows the client until it commits.
            let mut db = self.db.lock().unwrap();
            let tx = self.rt.block_on(db.transaction())?;
            for (i, (section, dense)) in parts.iter().zip(vectors).enumerate() {
                // Bound first: a temporary built inside `vec![...]` would be dropped at the end of that statement.
                let uri = note_uri(&self.collection, path);
                let ttl = title(path);
                let no_tags: Vec<String> = Vec::new();
                let meta = json!({ "path": path, "folders": folders, "section": i });
                let vec_txt = vector_text(&dense);
                let params: Vec<&(dyn tokio_postgres::types::ToSql + Sync)> = vec![
                    &uri,
                    &ttl,
                    &section.heading,
                    &section.text,
                    &no_tags,
                    &meta,
                    &vec_txt,
                    &fingerprint,
                    &self.embedding,
                ];
                self.rt.block_on(tx.execute(INSERT, &params))?;
            }
            self.rt.block_on(tx.commit())?;
            synced.embedded += 1;
            synced.sections += parts.len();
        }
        Ok(synced)
    }

    /// Notes whose sections best match a question by meaning, best first.
    pub fn search(&self, library: &Library, query: &str, folder: &str, limit: usize) -> Result<Value> {
        let query = query.trim();
        if query.is_empty() {
            bail!("say what you're looking for");
        }
        let folder = library.show(&library.resolve(folder)?);
        let mut notes = Vec::new();
        match self.sync(library, Some(SYNC_DURING_SEARCH)) {
            Ok(s) if s.waiting > 0 => notes.push(format!("{} notes changed lately aren't indexed yet; search by words finds them", s.waiting)),
            Ok(_) => {}
            Err(e) => {
                if self.dims.get().is_none() {
                    return Err(e.context("the index isn't ready"));
                }
                notes.push(format!("the index may be behind, as syncing failed: {e:#}"));
            }
        }

        // The two legs searched apart and fused by rank (RRF), as the memory server's index does; a query whose terms
        // match nothing falls back to meaning alone.
        let dense = self.embed(&[query_text(query)])?.remove(0);
        let folder_cond = if folder.is_empty() {
            String::new()
        } else {
            format!(" AND meta->'folders' @> '{}'::jsonb", json!([folder]).to_string().replace('\'', "''"))
        };
        let mut fused: Vec<(String, f64)> = Vec::new();
        let mut add = |uris: Vec<String>| {
            for (rank, uri) in uris.into_iter().enumerate() {
                match fused.iter_mut().find(|(u, _)| *u == uri) {
                    Some((_, s)) => *s += 1.0 / (60.0 + rank as f64 + 1.0),
                    None => fused.push((uri, 1.0 / (60.0 + rank as f64 + 1.0))),
                }
            }
        };
        // One lock for the three queries below; nothing else takes db while they run.
        let db = self.db.lock().unwrap();
        let rows = self.block_on(db.query(
            &format!(
                "SELECT uri FROM knowledge.chunks WHERE source_type = 'vault-section' AND embedding IS NOT NULL{folder_cond} \
                 ORDER BY embedding <=> '{}'::vector LIMIT 40",
                vector_text(&dense)
            ),
            &[],
        ))?;
        add(rows.iter().map(|r| r.get(0)).collect());
        let escaped = query.replace('\'', "''");
        let rows = self.block_on(db.query(
            &format!(
                "SELECT uri FROM knowledge.chunks WHERE source_type = 'vault-section' AND tsv @@ websearch_to_tsquery('english', '{escaped}'){folder_cond} \
                 ORDER BY ts_rank(tsv, websearch_to_tsquery('english', '{escaped}')) DESC LIMIT 25"
            ),
            &[],
        ))?;
        add(rows.iter().map(|r| r.get(0)).collect());
        fused.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
        let order: Vec<String> = fused.into_iter().take(25).map(|(u, _)| u).collect();
        let rows = self.block_on(db.query(
            "SELECT uri, heading, content FROM knowledge.chunks WHERE source_type = 'vault-section' AND uri = ANY($1)",
            &[&order],
        ))?;
        let by_uri: HashMap<String, (String, String)> = rows.iter().map(|r| (r.get(0), (r.get(1), r.get(2)))).collect();
        let prefix = format!("vault://{}/", self.collection);
        let hits: Vec<Hit> = order
            .iter()
            .filter_map(|uri| {
                let path = uri.strip_prefix(&prefix)?;
                let (heading, text) = by_uri.get(uri)?;
                Some(Hit { path: path.into(), heading: heading.clone(), text: text.clone(), score: None })
            })
            .collect();

        let documents: Vec<String> = hits.iter().map(|h| clip(&format!("{}\n{}", h.label(), h.text), MAX_SECTION).0).collect();
        let ranked = if documents.is_empty() {
            hits
        } else {
            match self.rerank(query, &documents) {
                Ok(scores) => {
                    let mut hits: Vec<Hit> = hits.into_iter().zip(scores).map(|(h, s)| Hit { score: Some(s), ..h }).collect();
                    hits.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap_or(std::cmp::Ordering::Equal));
                    hits
                }
                Err(e) => {
                    notes.push(format!("unranked, as the reranker failed: {e:#}"));
                    hits
                }
            }
        };

        Ok(json!({
            "query": query,
            "notes": best_per_note(ranked, limit.clamp(1, 20)),
            "note": if notes.is_empty() { Value::Null } else { json!(notes.join("; ")) },
        }))
    }
}

#[derive(Default)]
struct Indexed {
    fingerprint: String,
    model: String,
}

struct Hit {
    path: String,
    heading: String,
    text: String,
    score: Option<f64>,
}

impl Hit {
    fn label(&self) -> String {
        if self.heading.is_empty() { title(&self.path) } else { format!("{} › {}", title(&self.path), self.heading) }
    }
}

/// One entry per note, at its best section, with the headings of its other matching sections.
fn best_per_note(hits: Vec<Hit>, limit: usize) -> Vec<Value> {
    let mut order: Vec<String> = Vec::new();
    let mut by_note: HashMap<String, (Hit, Vec<String>)> = HashMap::new();
    for hit in hits {
        match by_note.get_mut(&hit.path) {
            Some((_, more)) => {
                if !hit.heading.is_empty() && !more.contains(&hit.heading) {
                    more.push(hit.heading);
                }
            }
            None => {
                order.push(hit.path.clone());
                by_note.insert(hit.path.clone(), (hit, Vec::new()));
            }
        }
    }
    order
        .into_iter()
        .take(limit)
        .map(|path| {
            let (best, more) = by_note.remove(&path).unwrap();
            let mut entry = json!({ "path": best.path, "excerpt": clip(best.text.trim(), 400).0 });
            if !best.heading.is_empty() {
                entry["section"] = json!(best.heading);
            }
            if let Some(score) = best.score {
                entry["relevance"] = json!((score * 100.0).round() / 100.0);
            }
            if !more.is_empty() {
                entry["also_in"] = json!(more);
            }
            entry
        })
        .collect()
}

/// Which notes to embed (new, changed, or embedded by another model) and which to drop (gone from the vault).
struct Plan {
    embed: Vec<String>,
    drop: Vec<String>,
}

fn plan(disk: &BTreeMap<String, String>, indexed: &HashMap<String, Indexed>, model: &str) -> Plan {
    let embed = disk
        .iter()
        .filter(|(path, raw)| {
            indexed.get(*path).is_none_or(|old| old.model != model || old.fingerprint != fingerprint(raw.as_bytes()))
        })
        .map(|(path, _)| path.clone())
        .collect();
    let mut drop: Vec<String> = indexed.keys().filter(|path| !disk.contains_key(*path)).cloned().collect();
    drop.sort();
    Plan { embed, drop }
}

// ---- sections

#[derive(Debug, PartialEq)]
pub struct Section {
    /// The headings above it, outermost first, joined with " › "; empty before the first heading.
    pub heading: String,
    pub text: String,
}

/// A note cut at its headings (outside code blocks), then held between MIN_SECTION and MAX_SECTION. Its tags lead
/// the first section. A note with no text is one section of its name.
pub fn sections(path: &str, raw: &str) -> Vec<Section> {
    let note = Note::parse(raw);
    let mut cut: Vec<Section> = Vec::new();
    let mut stack: Vec<(usize, String)> = Vec::new();
    let mut current = Section { heading: String::new(), text: String::new() };
    let mut fence = false;
    for line in note.body.lines() {
        let trimmed = line.trim_start();
        if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
            fence = !fence;
        }
        let level = trimmed.chars().take_while(|&c| c == '#').count();
        let is_heading = !fence && (1..=6).contains(&level) && trimmed[level..].starts_with([' ', '\t']);
        if is_heading {
            if !current.text.trim().is_empty() {
                cut.push(current);
            }
            stack.retain(|(l, _)| *l < level);
            stack.push((level, trimmed[level..].trim().trim_end_matches('#').trim().to_string()));
            current = Section { heading: stack.iter().map(|(_, h)| h.as_str()).collect::<Vec<_>>().join(" › "), text: String::new() };
        }
        current.text.push_str(line);
        current.text.push('\n');
    }
    if !current.text.trim().is_empty() {
        cut.push(current);
    }

    let tags = note.list("tags");
    if !tags.is_empty() {
        let line = format!("tags: {}\n", tags.join(", "));
        match cut.first_mut() {
            Some(first) => first.text.insert_str(0, &line),
            None => cut.push(Section { heading: String::new(), text: line }),
        }
    }
    if cut.is_empty() {
        return vec![Section { heading: String::new(), text: title(path) }];
    }

    // A short section joins the one after it, keeping its own heading.
    let mut joined: Vec<Section> = Vec::new();
    for section in cut {
        match joined.last_mut() {
            Some(last) if last.text.trim().chars().count() < MIN_SECTION => last.text.push_str(&section.text),
            _ => joined.push(section),
        }
    }
    joined.into_iter().flat_map(split).collect()
}

/// A section over MAX_SECTION, split between paragraphs (or, for one long paragraph, anywhere).
fn split(section: Section) -> Vec<Section> {
    if section.text.chars().count() <= MAX_SECTION {
        return vec![section];
    }
    let mut pieces: Vec<String> = Vec::new();
    let mut piece = String::new();
    for paragraph in section.text.split_inclusive("\n\n") {
        if !piece.is_empty() && piece.chars().count() + paragraph.chars().count() > MAX_SECTION {
            pieces.push(std::mem::take(&mut piece));
        }
        piece.push_str(paragraph);
        while piece.chars().count() > MAX_SECTION {
            let at = piece.char_indices().nth(MAX_SECTION).map_or(piece.len(), |(i, _)| i);
            let rest = piece.split_off(at);
            pieces.push(std::mem::replace(&mut piece, rest));
        }
    }
    if !piece.trim().is_empty() {
        pieces.push(piece);
    }
    pieces.into_iter().map(|text| Section { heading: section.heading.clone(), text }).collect()
}

/// A note's name: its file name without ".md".
fn title(path: &str) -> String {
    let name = path.rsplit('/').next().unwrap_or(path);
    name.strip_suffix(".md").unwrap_or(name).to_string()
}

/// Whether a note is in one of the excluded folders (or below it).
fn excluded(path: &str, folders: &[String]) -> bool {
    folders.iter().any(|f| path.strip_prefix(f.as_str()).is_some_and(|rest| rest.starts_with('/')))
}

/// Every folder a note is in, outermost first: "Worlds/Vantle/Skerry.md" is in "Worlds" and "Worlds/Vantle".
fn folders(path: &str) -> Vec<String> {
    let parts: Vec<&str> = path.split('/').collect();
    (1..parts.len()).map(|n| parts[..n].join("/")).collect()
}

/// A note's chunks' uri in the knowledge database: vault://<collection>/<path>.
fn note_uri(collection: &str, path: &str) -> String {
    format!("vault://{collection}/{path}")
}

/// Bind the Rust string as text so PostgreSQL handles the conversion to pgvector.
fn vector_text(v: &[f32]) -> String {
    format!("[{}]", v.iter().map(|x| x.to_string()).collect::<Vec<_>>().join(","))
}

// EmbeddingGemma's own prompts for retrieval.
fn query_text(query: &str) -> String {
    format!("task: search result | query: {query}")
}

fn document_text(path: &str, section: &Section) -> String {
    let title = if section.heading.is_empty() { title(path) } else { format!("{} › {}", title(path), section.heading) };
    format!("title: {title} | text: {}", section.text.trim())
}

// ---- keeping the index in step

/// Syncs, then again whenever a note changes (events settle for five seconds) and at least hourly. While nabu or
/// database is down, it retries each minute.
pub fn watch(library: &Library, index: &Index) -> Result<()> {
    use notify_debouncer_mini::{new_debouncer, notify::RecursiveMode};
    let (tx, rx) = std::sync::mpsc::channel();
    let mut debouncer = new_debouncer(Duration::from_secs(5), tx)?;
    // Watching first, so nothing saved during the first sync is missed.
    debouncer.watcher().watch(&library.root, RecursiveMode::Recursive)?;
    let mut due = true;
    loop {
        if due {
            match index.sync(library, None) {
                Ok(s) => {
                    if s.embedded + s.dropped > 0 {
                        eprintln!("notes: embedded {} notes ({} sections), dropped {}", s.embedded, s.sections, s.dropped);
                    }
                    due = false;
                }
                Err(e) => eprintln!("notes: syncing the index failed, retrying in a minute: {e:#}"),
            }
        }
        let wait = if due { Duration::from_secs(60) } else { Duration::from_secs(3600) };
        match rx.recv_timeout(wait) {
            Ok(Ok(events)) => due |= events.iter().any(|e| is_note_change(&library.root, &e.path)),
            Ok(Err(e)) => eprintln!("notes: watching the vault: {e}"),
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => due = true,
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => bail!("the vault watcher stopped"),
        }
    }
}

/// A visible Markdown file (or a folder, which may have been moved with notes in it), not Obsidian's own files.
fn is_note_change(root: &std::path::Path, path: &std::path::Path) -> bool {
    let Ok(rel) = path.strip_prefix(root) else { return false };
    if rel.components().any(|c| c.as_os_str().to_string_lossy().starts_with('.')) {
        return false;
    }
    let name = rel.to_string_lossy();
    name.ends_with(".md") || path.extension().is_none()
}

#[cfg(test)]
#[path = "meaning_tests.rs"]
mod tests;
