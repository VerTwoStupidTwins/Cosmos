use crate::{
    Config,
    library::{Book, hash, sections},
};
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use tokio_postgres::Client;

pub async fn sync(db: &mut Client, c: &Config, b: Book, reset: bool) -> Result<Value> {
    let tx = db.transaction().await?;
    tx.batch_execute(include_str!("schema.sql")).await?;
    let revision = hash(&serde_json::to_string(&(&b.titles, &b.docs))?);
    let names: Vec<_> = b.titles.keys().cloned().collect();
    let ids: Vec<_> = b.docs.keys().cloned().collect();
    // A partial NAS tree must never silently retire an entire wiki, even on rebuild.
    if let Some(row) = tx
        .query_opt(
            "SELECT name FROM wiki.collections WHERE NOT(name=ANY($1)) LIMIT 1",
            &[&names],
        )
        .await?
    {
        anyhow::bail!("missing indexed wiki {}", row.get::<_, String>(0));
    }
    if reset {
        tx.execute("DELETE FROM wiki.collections", &[]).await?;
    }
    let removed = tx
        .execute("DELETE FROM wiki.documents WHERE NOT(id=ANY($1))", &[&ids])
        .await?;
    for (key, title) in b.titles {
        tx.execute("INSERT INTO wiki.collections VALUES ($1,$2) ON CONFLICT(name) DO UPDATE SET title=excluded.title",&[&key,&title]).await?;
    }
    let mut changed = 0;
    for (id, doc) in b.docs {
        let fp = hash(&doc.to_string());
        if tx
            .query_opt(
                "SELECT 1 FROM wiki.documents WHERE id=$1 AND fingerprint=$2",
                &[&id, &fp],
            )
            .await?
            .is_some()
        {
            continue;
        }
        changed += 1;
        tx.execute("DELETE FROM wiki.documents WHERE id=$1", &[&id])
            .await?;
        let wiki = doc["wiki"].as_str().unwrap();
        tx.execute(
            "INSERT INTO wiki.documents VALUES ($1,$2,$3,$4)",
            &[&id, &wiki, &fp, &doc],
        )
        .await?;
        let labels = format!(
            "{} {} {} {} {}",
            id, doc["title"], doc["description"], doc["aliases"], doc["tags"]
        );
        for (heading, body) in sections(doc["body"].as_str().unwrap()) {
            tx.execute(
                "INSERT INTO wiki.sections(document,heading,body,labels) VALUES ($1,$2,$3,$4)",
                &[&id, &heading, &body, &labels],
            )
            .await?;
        }
    }
    tx.execute("INSERT INTO wiki.index_state(singleton,revision) VALUES(true,$1) ON CONFLICT(singleton) DO UPDATE SET revision=$1,indexed_at=now() WHERE wiki.index_state.revision<>$1",&[&revision]).await?;
    tx.execute("DELETE FROM wiki.embeddings WHERE model<>$1", &[&c.model])
        .await?;
    tx.commit().await?;
    // Publish keyword search first. Missing embeddings can be resumed after a model outage.
    let mut embedded = 0;
    if let Some(url) = &c.models {
        let rows=db.query("SELECT id,labels,heading,body FROM wiki.sections LEFT JOIN wiki.embeddings ON section=id WHERE section IS NULL ORDER BY id",&[]).await?;
        for batch in rows.chunks(4) {
            let inputs: Vec<_> = batch
                .iter()
                .map(|r| {
                    format!(
                        "title: {} {} | text: {}",
                        r.get::<_, String>(1),
                        r.get::<_, String>(2),
                        r.get::<_, String>(3)
                    )
                })
                .collect();
            let vectors = crate::retrieval::embed(url, &c.model, inputs).await?;
            let tx = db.transaction().await?;
            for (r, v) in batch.iter().zip(vectors) {
                let sid: i64 = r.get(0);
                ensure!(
                    tx.execute(
                        "INSERT INTO wiki.embeddings VALUES ($1,$2,$3::text::vector)",
                        &[&sid, &c.model, &v]
                    )
                    .await?
                        == 1
                );
                embedded += 1;
            }
            tx.commit().await?;
        }
    }
    Ok(json!({"revision":revision,"changed":changed,"removed":removed,"embedded":embedded}))
}
