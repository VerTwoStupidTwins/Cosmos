//! The wire snapshot contains only authored Markdown. Parse it again on the receiving side.
use anyhow::{Context, Result, bail, ensure};
use regex::Regex;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Component, Path},
};
use yaml_rust2::{Yaml, YamlLoader};
pub type Files = BTreeMap<String, String>;
pub fn hash(s: &str) -> String {
    format!("{:x}", Sha256::digest(s))
}
pub fn load(root: &Path) -> Result<Files> {
    fn visit(root: &Path, p: &Path, out: &mut Files) -> Result<()> {
        for e in fs::read_dir(p)? {
            let e = e?;
            let path = e.path();
            if e.file_name().to_string_lossy().starts_with('.') {
                continue;
            }
            let t = e.file_type()?;
            ensure!(!t.is_symlink(), "symlink {}", path.display());
            if t.is_dir() {
                visit(root, &path, out)?
            } else {
                ensure!(
                    t.is_file() && path.extension().is_some_and(|s| s == "md"),
                    "expected Markdown {}",
                    path.display()
                );
                out.insert(
                    path.strip_prefix(root)?
                        .to_str()
                        .context("non UTF-8 path")?
                        .to_string(),
                    fs::read_to_string(path)?,
                );
            }
        }
        Ok(())
    }
    let mut out = Files::new();
    visit(root, root, &mut out)?;
    // A single bundle remains usable when copied without the parent catalog.
    if out
        .get("index.md")
        .is_some_and(|s| s.contains("okf_version:"))
    {
        let name = root
            .canonicalize()?
            .file_name()
            .context("bundle directory")?
            .to_string_lossy()
            .into_owned();
        let mut files: Files = out
            .into_iter()
            .map(|(p, s)| (format!("{name}/{p}"), s))
            .collect();
        files.insert("index.md".into(), format!("* [Bundle]({name}/index.md)"));
        return Ok(files);
    }
    Ok(out)
}
fn resolve(file: &str, target: &str) -> Result<String> {
    let mut dir = Path::new(file).parent().unwrap().to_owned();
    if target.starts_with('/') {
        dir = Path::new(file.split('/').next().unwrap()).to_owned();
    }
    for part in target
        .trim_start_matches('/')
        .split('#')
        .next()
        .unwrap()
        .split('/')
    {
        match part {
            "" | "." => {}
            ".." => {
                ensure!(dir.pop(), "outside library")
            }
            v => dir.push(v),
        }
    }
    let result = dir.to_string_lossy().to_string();
    if file.contains('/') {
        ensure!(
            result.split('/').next() == file.split('/').next(),
            "outside bundle"
        )
    }
    Ok(result)
}
fn strings(y: &Yaml) -> Result<Vec<String>> {
    if y.is_badvalue() {
        return Ok(vec![]);
    }
    y.as_vec()
        .context("expected a list")?
        .iter()
        .map(|x| Ok(x.as_str().context("expected text")?.to_owned()))
        .collect()
}
pub struct Book {
    pub titles: BTreeMap<String, String>,
    pub docs: BTreeMap<String, Value>,
}
pub fn parse(files: &Files) -> Result<Book> {
    ensure!(files.contains_key("index.md"), "missing catalog");
    let mut titles = BTreeMap::new();
    let mut docs = BTreeMap::new();
    let mut indexed = BTreeSet::new();
    let mut paths = BTreeMap::new();
    let link = Regex::new(r"\]\(([^)]+)\)")?;
    let stable = Regex::new(r"^[a-z0-9-]+\.[a-z0-9-]+$")?;
    for (path, raw) in files {
        ensure!(
            path.ends_with(".md")
                && Path::new(path)
                    .components()
                    .all(|c| matches!(c, Component::Normal(_)))
                && !path.split('/').any(|s| s.starts_with('.')),
            "invalid path {path}"
        );
        let text = raw.replace("\r\n", "\n");
        let name = path.rsplit('/').next().unwrap();
        let (meta, body) = if let Some(s) = text.strip_prefix("---\n") {
            let (m, b) = s.split_once("\n---\n").context(path.clone())?;
            let mut y = YamlLoader::load_from_str(m).with_context(|| path.clone())?;
            ensure!(y.len() == 1 && y[0].as_hash().is_some(), "bad YAML {path}");
            (y.remove(0), b)
        } else {
            (Yaml::BadValue, text.as_str())
        };
        for m in link.captures_iter(body) {
            let dest = &m[1];
            if dest.contains("://") || dest.starts_with('#') {
                continue;
            }
            let t = resolve(path, dest)?;
            ensure!(files.contains_key(&t), "{path}: missing {t}");
            if name == "index.md" {
                indexed.insert(t);
            }
        }
        let Some((wiki, local)) = path.split_once('/') else {
            ensure!(
                matches!(name, "index.md" | "AGENTS.md"),
                "unknown catalog file"
            );
            continue;
        };
        let get = |s: &str| {
            meta[s]
                .as_str()
                .filter(|s| !s.is_empty())
                .with_context(|| format!("{path}: missing {s}"))
        };
        if local == "index.md" {
            ensure!(get("okf_version")? == "0.3", "OKF version");
            titles.insert(wiki.into(), get("title")?.to_owned());
            continue;
        }
        if matches!(name, "index.md" | "log.md" | "AGENTS.md") {
            continue;
        }
        let id = get("x-knowledge-id")?;
        ensure!(
            stable.is_match(id) && id.split('.').next() == Some(wiki),
            "bad id {id}"
        );
        let mut sources = vec![];
        let mut seen = BTreeSet::new();
        if let Some(entries) = meta["sources"].as_vec() {
            for entry in entries {
                let sid = entry["id"].as_str().context("source ID")?;
                ensure!(seen.insert(sid), "duplicate source {path}");
                let target = resolve(path, entry["resource"].as_str().context("resource")?)?;
                sources.push(json!({"path":target,"locator":entry["title"].as_str(),"key":sid}));
            }
        }
        let kind = get("type")?;
        if kind == "Source" {
            ensure!(
                get("x-knowledge-sha256")?
                    .bytes()
                    .all(|b| b.is_ascii_hexdigit())
                    && get("x-knowledge-sha256")?.len() == 64
                    && !get("x-knowledge-file")?.contains('/'),
                "invalid reference {path}"
            )
        } else {
            ensure!(!sources.is_empty(), "no provenance {path}")
        }
        let mut related = strings(&meta["x-knowledge-related"])?;
        related.extend(strings(&meta["x-knowledge-crosslinks"])?);
        let v = json!({"id":id,"wiki":wiki,"title":get("title")?,"kind":kind,"description":get("description")?,"status":get("status")?,"tags":strings(&meta["tags"])?,"aliases":strings(&meta["x-knowledge-aliases"])?,"related":related,"sources":sources,"path":path,"body":body.trim(),"file":meta["x-knowledge-file"].as_str(),"sha256":meta["x-knowledge-sha256"].as_str(),"original":meta["resource"].as_str()});
        paths.insert(path.clone(), id.to_string());
        ensure!(
            docs.insert(id.to_string(), v).is_none(),
            "duplicate id {id}"
        );
    }
    for path in files.keys() {
        ensure!(
            path == "index.md" || indexed.contains(path),
            "unindexed {path}"
        )
    }
    ensure!(!titles.is_empty(), "empty snapshot");
    let ids: BTreeSet<_> = docs.keys().cloned().collect();
    for (id, d) in &mut docs {
        ensure!(
            titles.contains_key(d["wiki"].as_str().unwrap()),
            "no wiki root {id}"
        );
        for x in d["related"].as_array().unwrap() {
            let x = x.as_str().unwrap();
            if !ids.contains(x) && titles.contains_key(x.split('.').next().unwrap()) {
                bail!("{id}: missing related {x}")
            }
        }
        for s in d["sources"].as_array_mut().unwrap().iter_mut() {
            s["id"] = json!(
                paths
                    .get(s["path"].as_str().unwrap())
                    .context("unknown citation")?
            );
        }
    }
    for k in titles.keys() {
        ensure!(docs.values().any(|d| d["wiki"] == *k), "empty wiki {k}")
    }
    Ok(Book { titles, docs })
}

// Keep a table, paragraph or equation intact. Short sections share context.
pub fn sections(body: &str) -> Vec<(String, String)> {
    let mut out = vec![];
    let mut title = String::new();
    let mut text = String::new();
    for block in body.split("\n\n") {
        if !text.is_empty()
            && (text.len() + block.len() > 1800 || (block.starts_with('#') && text.len() > 650))
        {
            out.push((title.clone(), std::mem::take(&mut text)));
        }
        if block.starts_with('#') {
            title = block
                .lines()
                .next()
                .unwrap()
                .trim_start_matches('#')
                .trim()
                .to_owned();
        }
        text.push_str(block);
        text.push_str("\n\n");
    }
    if !text.trim().is_empty() {
        out.push((title, text))
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample() -> Files {
        [("index.md","* [Wiki](demo/index.md)"),("demo/index.md","---\nokf_version: '0.3'\ntitle: Demo\n---\n* [Ref](ref.md)"),("demo/ref.md","---\ntype: Source\nx-knowledge-id: demo.reference\nx-knowledge-file: example.pdf\nx-knowledge-sha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'\ntitle: Example\ndescription: Example reference\nstatus: draft\n---\n# Example")].into_iter().map(|(k,v)|(k.into(),v.into())).collect()
    }
    #[test]
    fn validate_links_and_ids() {
        let mut files = sample();
        assert!(parse(&files).is_ok());
        files.insert("demo/copy.md".into(), files["demo/ref.md"].clone());
        files
            .get_mut("demo/index.md")
            .unwrap()
            .push_str("\n* [Copy](copy.md)");
        assert!(parse(&files).is_err());
        files.remove("demo/copy.md");
        assert!(parse(&files).is_err());
        assert!(resolve("a/b.md", "../b/x.md").is_err());
    }
    #[test]
    fn no_binary_or_symlink() {
        let d = tempfile::tempdir().unwrap();
        fs::write(d.path().join("file.pdf"), "not markdown").unwrap();
        assert!(load(d.path()).is_err());
        let s = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(d.path(), s.path().join("links")).unwrap();
        assert!(load(s.path()).is_err());
    }
    #[test]
    fn bad_metadata() {
        for edit in [
            "title: Duplicate",
            "x-knowledge-related: [demo.absent]",
            "x-knowledge-id: broken",
        ] {
            let mut f = sample();
            let s = f.get_mut("demo/ref.md").unwrap();
            *s = s.replace("status: draft", &format!("status: draft\n{edit}"));
            assert!(parse(&f).is_err());
        }
    }
    #[test]
    fn section_boundaries() {
        let body = format!(
            "# First\n\n{}\n\n## Second\n\n|A|B|\n|---|---|\n|C|D|",
            "words ".repeat(130)
        );
        let parts = sections(&body);
        assert_eq!(parts.len(), 2);
        assert_eq!(parts[1].0, "Second");
        assert!(parts[1].1.contains("|C|D|"));
    }
}
