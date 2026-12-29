"""Offline routing hints. Stable IDs, titles and aliases come from the Markdown."""
from collections import Counter
from pathlib import Path
from urllib.parse import urlsplit
import re
import unicodedata

import yaml

# The first name is the preferred category. Extra phrases also work for loose books.
SUBJECTS = [
    ("metrology", "Measurement science and metrology", "metrology|measurement uncertainty|calibration|measurement science"),
    ("manufacturing", "Material genealogy and traceability", "material genealogy|traceability|digital thread"),
    ("manufacturing", "Process mining", "process mining|event logs|conformance checking"),
    ("casting", "Ceramic and slurry science", "ceramic|slurry|investment casting|ceramic shells"),
    ("quality-engineering", "Quality management systems", "quality management|iso 9001|quality systems"),
    ("quality-engineering", "Reliability engineering", "reliability|failure mode|maintenance"),
    ("data-analysis", "Industrial design of experiments", "design of experiments|factorial design|response surface|randomized blocks"),
    ("quality-engineering", "Advanced statistical process control", "statistical process control|control charts|process capability"),
    ("manufacturing", "Manufacturing operations management", "manufacturing operations|manufacturing execution|isa 95"),
    ("industrial-automation", "Industrial database architecture", "database|postgresql|time series data|iotdb"),
    ("industrial-automation", "Industrial HMI and human factors", "hmi|human factors|control room|human machine interface"),
    ("data-analysis", "Predictive quality and machine learning", "predictive quality|machine learning|classification|regression"),
    ("operations-research", "Discrete-event simulation", "discrete event|simulation modeling|queueing"),
    ("operations-research", "Operations research", "operations research|optimization|linear programming"),
    ("data-analysis", "Causal inference", "causal|causality|treatment effects"),
]


def valid_hints(folder, url):
    if not isinstance(folder, str) or not isinstance(url, str):
        return False
    if "/" in folder or len(folder) > 255 or not folder.isprintable():
        return False
    if not url:
        return True
    try:
        uri = urlsplit(url)
        return (len(url) <= 2048 and uri.scheme in ("https", "http") and bool(uri.hostname)
                and uri.username is None and url.isprintable() and not re.search(r"[\s<>]", url))
    except ValueError:
        return False


def slug(text):
    ascii_text = unicodedata.normalize("NFKD", text).encode("ascii", "ignore").decode()
    return re.sub("[^a-z0-9]+", "-", ascii_text.lower())[:72].strip("-")


def label(text):
    return re.sub(r"^\d+\s*[-._)]\s*", "", text).strip()


def words(text):
    return set(re.findall(r"[a-z0-9]{4,}", text.lower())) - {
        "that", "this", "from", "with", "using", "have", "their", "into", "about",
        "data", "analysis", "between", "there", "which", "other", "through", "these",
    }


def frontmatter(path):
    text = path.read_text()
    if not text.startswith("---\n"):
        return {}, text
    header, body = text[4:].split("\n---\n", 1)
    return yaml.safe_load(header), body


class Catalog:
    def __init__(self, root=None):
        self.wikis = set()
        self.pages = {}
        self.sources = {}
        self.categories = {}
        if root is None:
            return
        self.root = Path(root)
        for path in sorted(self.root.rglob("*.md")):
            rel = path.relative_to(self.root)
            if path.is_symlink() or any(p.startswith(".") for p in rel.parts):
                continue
            if len(rel.parts) < 2:
                continue
            wiki = rel.parts[0]
            if path.name == "index.md":
                if len(rel.parts) == 2:
                    self.wikis.add(wiki)
                elif len(rel.parts) == 4 and rel.parts[1] == "concepts":
                    heading = re.search(r"^# (.+)", path.read_text(), re.M)
                    for key in [path.parent.name, heading[1] if heading else ""]:
                        if key:
                            self.categories[wiki, slug(key)] = path.parent.name
                continue
            data, _ = frontmatter(path)
            if ident := data.get("x-knowledge-id"):
                self.pages[ident] = rel, data
                if data.get("x-knowledge-sha256"):
                    self.sources[wiki, data["x-knowledge-sha256"].lower()] = ident

    def matches(self, title, body=""):
        scores = Counter()
        focus, context = words(title), words(body)
        for ident, (_, data) in self.pages.items():
            if data.get("type") == "Source":
                continue
            labels = [data["title"], *data.get("x-knowledge-aliases", [])]
            terms = words(" ".join(labels))
            score = 3 * len(terms & focus) + len(terms & context)
            if score >= 3 or (score >= 2 and len(terms) <= 4):
                scores[ident] = score
        return [key for key, _ in scores.most_common(5)]

    def route(self, folder, title, sample=""):
        folder = label(folder)
        if slug(folder) in ("ingest", "inbox", "downloads", "books", "sources", "pdfs"):
            folder = ""
        primary = None
        related = []
        for wiki, subject, phrases in SUBJECTS:
            if folder and slug(folder) == slug(subject):
                primary = wiki, subject
            rank = 0
            for weight, value in [(6, folder), (3, title), (1, sample[:4000])]:
                normalized = " " + slug_words(value) + " "
                rank += weight * sum(" " + p + " " in normalized for p in phrases.split("|"))
            if rank:
                related.append((rank, wiki, subject))
        related.sort(reverse=True)
        matches = self.matches(title, sample[:4000])
        if not primary:
            if existing := next((w for w in sorted(self.wikis)
                                 if (w, slug(folder)) in self.categories or w == slug(folder)), None):
                primary = existing, folder
            elif related and related[0][0] >= 2:
                primary = related[0][1:]
            elif matches:
                primary = matches[0].split(".")[0], folder or "General"
            else:
                primary = "unclassified", folder or "General"
        wiki, category = primary
        others = sorted({w for rank, w, _ in related if rank >= 2 and w != wiki}
                        | {i.split(".")[0] for i in matches if not i.startswith(wiki + ".")})
        return dict(wiki=wiki, category=category, secondary=others, matches=matches)


def slug_words(value):
    return re.sub("[^a-z0-9]+", " ", value.lower()).strip()
