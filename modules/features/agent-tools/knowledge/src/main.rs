//! Only validated Markdown crosses the publication boundary. Read tools never access the filesystem.
mod index;
mod library;
mod mcp;
mod retrieval;
use anyhow::{Context, Result, ensure};
use clap::{Parser, Subcommand};
use serde_json::{Value, json};
use std::{
    fs,
    io::{Read, Write},
    path::PathBuf,
    process::{Command, Stdio},
};
use tokio_postgres::{Client, NoTls};

#[derive(Parser)]
struct Args {
    #[arg(long, env = "KNOWLEDGE_ROOT")]
    root: Option<PathBuf>,
    #[arg(
        long,
        env = "KNOWLEDGE_SNAPSHOT",
        default_value = "/var/lib/knowledge/incoming/catalog.json"
    )]
    snapshot: PathBuf,
    #[command(flatten)]
    config: Config,
    #[command(subcommand)]
    op: Op,
}
#[derive(clap::Args, Clone)]
struct Config {
    #[arg(
        long,
        env = "KNOWLEDGE_DATABASE",
        default_value = "host=/run/postgresql dbname=homelab"
    )]
    database: String,
    #[arg(long, env = "KNOWLEDGE_MODELS")]
    models: Option<String>,
    #[arg(long, env = "KNOWLEDGE_MODEL", default_value = "embedding")]
    model: String,
}
#[derive(Subcommand)]
enum Op {
    Remote {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<String>,
    },
    Request,
    Lint,
    Publish,
    Receive,
    Index,
    Rebuild,
    List,
    Status,
    Stats,
    Serve,
    Search {
        query: String,
        #[arg(long, default_value = "")]
        wiki: String,
        #[arg(long)]
        sources: bool,
        #[arg(long, default_value_t = 5)]
        limit: usize,
        #[arg(long, default_value_t = 2000)]
        max_tokens: usize,
    },
    Read {
        id: String,
    },
    Related {
        id: String,
    },
    Sources {
        id: String,
    },
}
async fn connect(c: &Config) -> Result<Client> {
    let (db, connection) = tokio_postgres::connect(&c.database, NoTls).await?;
    tokio::spawn(async move {
        if let Err(e) = connection.await {
            eprintln!("database: {e}")
        }
    });
    Ok(db)
}
async fn query(c: &Config, op: Op) -> Result<Value> {
    let db = connect(c).await?;
    let (sql, params): (&str, Vec<String>) = match op {
        Op::Search {
            query,
            wiki,
            sources,
            limit,
            max_tokens,
        } => return retrieval::search(&db, c, &query, &wiki, sources, limit, max_tokens).await,
        Op::List => (
            "SELECT jsonb_build_object('wiki',name,'title',title) FROM wiki.collections ORDER BY name",
            vec![],
        ),
        Op::Read { id } => ("SELECT doc FROM wiki.documents WHERE id=$1", vec![id]),
        Op::Related { id } => (
            "SELECT doc - 'body' - 'sources' FROM wiki.documents WHERE id IN (SELECT target FROM wiki.relationships WHERE id=$1 UNION SELECT id FROM wiki.relationships WHERE target=$1) ORDER BY id",
            vec![id],
        ),
        Op::Sources { id } => (
            "WITH RECURSIVE refs(id) AS (SELECT $1::text UNION SELECT c.source->>'id' FROM wiki.citations c JOIN refs r USING(id)) SELECT jsonb_build_object('id',d.id,'file',doc->'file','sha256',doc->'sha256','title',doc->'title','original',doc->'original','locators',(SELECT jsonb_agg(DISTINCT source->>'locator') FROM wiki.citations WHERE source->>'id'=d.id AND id IN (SELECT id FROM refs))) FROM wiki.documents d JOIN refs USING(id) WHERE doc->>'kind'='Source' ORDER BY d.id",
            vec![id],
        ),
        Op::Status | Op::Stats => (
            "SELECT jsonb_build_object('revision',revision,'indexed_at',indexed_at,'documents',(SELECT count(*) FROM wiki.documents),'sections',(SELECT count(*) FROM wiki.sections),'embedded',(SELECT count(*) FROM wiki.embeddings),'model',(SELECT min(model) FROM wiki.embeddings),'drafts',(SELECT count(*) FROM wiki.documents WHERE doc->>'status'='draft')) FROM wiki.index_state",
            vec![],
        ),
        _ => anyhow::bail!("not a read operation"),
    };
    let args: Vec<&(dyn tokio_postgres::types::ToSql + Sync)> =
        params.iter().map(|s| s as _).collect();
    let results: Vec<Value> = db
        .query(sql, &args)
        .await?
        .into_iter()
        .map(|r| r.get(0))
        .collect();
    Ok(json!({"results":results}))
}
fn receive(snapshot: &std::path::Path) -> Result<()> {
    let mut buf = Vec::new();
    std::io::stdin()
        .take(32 * 1024 * 1024 + 1)
        .read_to_end(&mut buf)?;
    ensure!(buf.len() <= 32 * 1024 * 1024, "oversize snapshot");
    let files: library::Files = serde_json::from_slice(&buf)?;
    let next = library::parse(&files)?;
    // An offline mount or a single exported bundle must not drop other collections.
    if snapshot.try_exists()? {
        let previous: library::Files = serde_json::from_slice(&fs::read(snapshot)?)?;
        for key in previous
            .keys()
            .filter(|k| k.ends_with("/index.md") && k.matches('/').count() == 1)
        {
            ensure!(
                next.titles.contains_key(key.split('/').next().unwrap()),
                "missing previously published root {key}"
            );
        }
    }
    let path = snapshot.with_extension(format!("{}.tmp", std::process::id()));
    let mut f = fs::File::create_new(&path)?;
    use std::os::unix::fs::PermissionsExt;
    f.set_permissions(fs::Permissions::from_mode(0o640))?;
    f.write_all(&buf)?;
    f.sync_all()?;
    fs::rename(path, snapshot)?;
    Ok(())
}
#[tokio::main]
async fn main() -> Result<()> {
    let Args {
        root,
        snapshot,
        config,
        op,
    } = Args::parse();
    let result = match op {
        Op::Lint | Op::Publish => {
            let root = match root {
                Some(p) => p,
                None => PathBuf::from(std::env::var("HOME")?).join("Knowledge/wikis"),
            };
            let files = library::load(&root)?;
            let b = library::parse(&files)?;
            if matches!(op, Op::Publish) {
                let mut proc = Command::new("ssh")
                    .args([
                        "-T",
                        "-o",
                        "BatchMode=yes",
                        "lugh.netbird.cloud",
                        "knowledge receive",
                    ])
                    .stdin(Stdio::piped())
                    .spawn()?;
                serde_json::to_writer(proc.stdin.take().context("SSH input")?, &files)?;
                ensure!(proc.wait()?.success(), "snapshot upload failed");
            }
            json!({"documents":b.docs.len(),"wikis":b.titles,"published":matches!(op,Op::Publish)})
        }
        Op::Remote { args } => {
            // A constant remote command keeps user-supplied queries out of shell syntax.
            let serve = args.first().is_some_and(|s| s == "serve");
            let mut cmd = Command::new("ssh");
            cmd.args(["-T", "-o", "BatchMode=yes", "lugh.netbird.cloud"]);
            if serve {
                cmd.arg("knowledge serve");
            } else {
                cmd.arg("knowledge request").stdin(Stdio::piped());
            }
            let mut child = cmd.spawn()?;
            if !serve {
                serde_json::to_writer(child.stdin.take().context("SSH input")?, &args)?;
            }
            ensure!(child.wait()?.success(), "remote knowledge command failed");
            return Ok(());
        }
        Op::Request => {
            let args: Vec<String> = serde_json::from_reader(std::io::stdin().take(16384))?;
            let parsed = Args::try_parse_from(std::iter::once("knowledge".into()).chain(args))?;
            query(&config, parsed.op).await?
        }
        Op::Receive => {
            receive(&snapshot)?;
            return Ok(());
        }
        Op::Serve => return mcp::serve(config).await,
        Op::Index | Op::Rebuild => {
            let files = serde_json::from_slice(&fs::read(snapshot)?)?;
            let b = library::parse(&files)?;
            let mut db = connect(&config).await?;
            ensure!(
                db.query_one("SELECT pg_try_advisory_lock(93231108)", &[])
                    .await?
                    .get::<_, bool>(0),
                "index already running"
            );
            index::sync(&mut db, &config, b, matches!(op, Op::Rebuild)).await?
        }
        other => query(&config, other).await?,
    };
    if let Err(e) = writeln!(std::io::stdout().lock(), "{result}")
        && e.kind() != std::io::ErrorKind::BrokenPipe
    {
        return Err(e.into());
    }
    Ok(())
}
