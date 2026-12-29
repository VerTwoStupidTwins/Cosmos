//! Same OpenAI-compatible model routes and Gemma prompts as the notes index.
use crate::Config;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::time::Duration;
use tokio_postgres::Client;
async fn model(url: String, body: Value) -> Result<Value> {
    tokio::task::spawn_blocking(move || {
        Ok(ureq::post(&url)
            .timeout(Duration::from_secs(15))
            .send_json(body)?
            .into_json()?)
    })
    .await?
}
pub async fn embed(url: &str, name: &str, input: Vec<String>) -> Result<Vec<String>> {
    let n = input.len();
    let result = model(
        format!("{url}/embeddings"),
        json!({"model":name,"input":input}),
    )
    .await?;
    let mut rows = result["data"].as_array().context("missing data")?.clone();
    rows.sort_by_key(|r| r["index"].as_u64());
    ensure!(rows.len() == n, "embedding count mismatch");
    rows.iter()
        .enumerate()
        .map(|(i, r)| {
            let v = r["embedding"].as_array().context("no vector")?;
            ensure!(
                r["index"] == i
                    && !v.is_empty()
                    && v.iter().all(Value::is_number)
                    && v.iter().any(|x| x.as_f64() != Some(0.0)),
                "invalid embedding"
            );
            Ok(r["embedding"].to_string())
        })
        .collect()
}
pub async fn search(
    db: &Client,
    c: &Config,
    q: &str,
    wiki: &str,
    sources: bool,
    limit: usize,
    budget: usize,
) -> Result<Value> {
    ensure!(
        !q.trim().is_empty() && q.len() <= 1200,
        "expected 1 to 1200 bytes"
    );
    let terms = q
        .split(|x: char| !x.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" OR ");
    let mut warnings = vec![];
    let mut dense = None;
    if let Some(url) = &c.models {
        match embed(
            url,
            &c.model,
            vec![format!("task: search result | query: {q}")],
        )
        .await
        {
            Ok(mut v) => dense = v.pop(),
            Err(_) => warnings.push("embedding unavailable"),
        }
    }
    let coverage=db.query_one("SELECT count(*),count(section) FILTER (WHERE model=$1 AND vector_dims(embedding)=vector_dims($2::text::vector)) FROM wiki.sections LEFT JOIN wiki.embeddings ON id=section",&[&c.model,&dense]).await?;
    let have: i64 = coverage.get(1);
    if have < coverage.get::<_, i64>(0) || have == 0 {
        warnings.push("partial or lexical-only search")
    }
    let rows = db
        .query(
            include_str!("search.sql"),
            &[&q, &wiki, &sources, &terms, &dense, &c.model],
        )
        .await?;
    let mut hits = vec![];
    for r in rows {
        let mut v: Value = r.get(0);
        v.as_object_mut()
            .unwrap()
            .retain(|_, value| !value.is_null());
        for citation in v["sources"].as_array_mut().unwrap() {
            citation.as_object_mut().unwrap().remove("path");
        }
        v["related"] = json!(r.get::<_, Vec<String>>(5));
        v["heading"] = json!(r.get::<_, String>(1));
        v["excerpt"] = json!(r.get::<_, String>(2).chars().take(1100).collect::<String>());
        hits.push((r.get::<_, bool>(3), r.get::<_, f64>(4), v));
    }
    if let Some(url) = &c.models
        && dense.is_some()
        && hits.len() > 1
    {
        let docs: Vec<_> = hits
            .iter()
            .take(10)
            .map(|(_, _, v)| {
                format!(
                    "{} {}",
                    v["title"],
                    v["excerpt"]
                        .as_str()
                        .unwrap()
                        .chars()
                        .take(620)
                        .collect::<String>()
                )
            })
            .collect();
        let result = model(
            format!("{url}/rerank"),
            json!({"model":"reranker","query":q,"documents":docs}),
        )
        .await;
        let mut seen = std::collections::HashSet::new();
        if let Ok(res) = result
            && let Some(scores) = res["results"].as_array()
            && scores.len() == docs.len()
            && scores.iter().all(|s| {
                s["index"]
                    .as_u64()
                    .is_some_and(|i| i < docs.len() as u64 && seen.insert(i))
                    && s["relevance_score"].is_number()
            })
        {
            for s in scores {
                hits[s["index"].as_u64().unwrap() as usize].1 +=
                    s["relevance_score"].as_f64().unwrap();
            }
        } else {
            warnings.push("reranker unavailable")
        }
    }
    hits.sort_by(|a, b| b.0.cmp(&a.0).then(b.1.total_cmp(&a.1)));
    let mut out = vec![];
    let mut left = budget.clamp(256, 16000) * 3;
    for (_, score, mut v) in hits.into_iter().take(limit.clamp(1, 20)) {
        v["score"] = json!(score);
        let excerpt = v["excerpt"].take();
        if v.to_string().len() + 64 >= left {
            for key in ["description", "related", "sources", "original", "sha256"] {
                v.as_object_mut().unwrap().remove(key);
            }
        }
        let cost = v.to_string().len() + 8;
        if left <= cost + 40 {
            break;
        }
        let mut clip = String::new();
        for ch in excerpt.as_str().unwrap().chars() {
            if clip.len() + ch.len_utf8() > (left - cost).min(700) {
                break;
            }
            clip.push(ch)
        }
        v["excerpt"] = json!(clip);
        left = left.saturating_sub(v.to_string().len() + 1);
        out.push(v)
    }
    Ok(json!({"results":out,"warnings":warnings}))
}
