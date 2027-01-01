import { marked, type Token, type Tokens } from "marked";
import type { ReactNode } from "react";
import {
  defineFacet,
  SIGN_IN_STORAGE,
  Translations,
} from "@earendil-works/pi-roam/v1";
import { appView, FolderIcon } from "@earendil-works/pi-roam/v1/web";
import { useEffect, useRef, useState } from "react";
import { hermes } from "./plugin.ts";
import styles from "./knowledge.module.css";
// The host provides marked. Render a limited set of tokens as React text,
// keeping embedded HTML, links and images away from the browser's network.
function blocks(tokens: Token[]): ReactNode {
  return tokens.map((t, i) => {
    switch (t.type) {
      case "heading":
        return <h3 key={i}>{blocks(t.tokens)}</h3>;
      case "paragraph":
        return <p key={i}>{blocks(t.tokens)}</p>;
      case "strong":
        return <strong key={i}>{blocks(t.tokens)}</strong>;
      case "em":
        return <em key={i}>{blocks(t.tokens)}</em>;
      case "code":
        return <pre key={i}>{t.text}</pre>;
      case "codespan":
        return <code key={i}>{t.text}</code>;
      case "list": {
        const Tag = t.ordered ? "ol" : "ul";
        return (
          <Tag key={i}>
            {t.items.map((item: Tokens.ListItem, n: number) => (
              <li key={n}>{blocks(item.tokens)}</li>
            ))}
          </Tag>
        );
      }
      case "blockquote":
        return <blockquote key={i}>{blocks(t.tokens)}</blockquote>;
      case "text":
        return t.tokens ? <span key={i}>{blocks(t.tokens)}</span> : t.text;
      case "link":
      case "image":
        return t.text;
      case "space":
        return null;
      default:
        return t.raw;
    }
  });
}

function Article({ body }: { body: string }) {
  return <article>{blocks(marked.lexer(body))}</article>;
}

const messages = hermes.messages({ en: { library: "Knowledge" } });
export default defineFacet((_, self) => {
  self.contribute(Translations, messages.translations);
  appView(self, {
    id: hermes.app("knowledge"),
    title: messages.message("library"),
    icon: FolderIcon,
    component: Library,
  });
});

type Row = {
  id: string;
  wiki: string;
  title: string;
  kind?: string;
  status?: string;
  description?: string;
  excerpt?: string;
  body?: string;
  locators?: string[];
  sources?: { id: string; locator?: string }[];
};
type View = { action: string; value: string; page?: number };
type Data = {
  center?: Row;
  results?: Row[];
  text?: string;
  warnings?: string[];
  preview?: { books: string[]; diff: string; code: string; create: boolean };
};
const tabs = [
  ["list", "Library"],
  ["inbox", "Inbox"],
  ["books", "Batches"],
  ["intake-status", "Receipts"],
  ["proposals", "Review"],
] as const;

async function request(view: View, code?: string): Promise<Data> {
  const token = localStorage.getItem(SIGN_IN_STORAGE);
  if (!token) throw Error();
  const response = await fetch("/knowledge", {
    method: "POST",
    redirect: "error",
    headers: {
      "Content-Type": "application/json",
      Authorization: "Bearer " + token,
    },
    body: JSON.stringify({ ...view, code }),
  });
  if (!response.ok || token !== localStorage.getItem(SIGN_IN_STORAGE))
    throw Error();
  return response.json();
}

function Connections({
  center,
  neighbors,
  open,
}: {
  center: Row;
  neighbors: Row[];
  open: (action: string, id: string) => void;
}) {
  const [filter, setFilter] = useState("");
  const matches = neighbors.filter((r) =>
    (r.title + " " + (r.kind ?? ""))
      .toLowerCase()
      .includes(filter.toLowerCase()),
  );
  return (
    <>
      <section>
        <input
          aria-label="Filter connections"
          placeholder="Filter connections"
          value={filter}
          onChange={(e) => setFilter(e.target.value)}
        />
        {matches.length} connections
      </section>
      <div className={styles.network}>
        <button onClick={() => open("read", center.id)}>{center.title}</button>
        <div>
          {matches.map((row) => (
            <div key={row.id}>
              <button onClick={() => open("read", row.id)}>
                <small>
                  {row.kind}
                  {row.wiki ? " · " + row.wiki : ""}
                </small>
                <br />
                {row.title}
              </button>
              <button
                aria-label={"Explore connections for " + row.title}
                onClick={() => open("map", row.id)}
              >
                Explore →
              </button>
            </div>
          ))}
        </div>
      </div>
    </>
  );
}

async function connections(value: string): Promise<Data> {
  const [doc, related, sources] = await Promise.all(
    ["read", "related", "sources"].map((action) => request({ action, value })),
  );
  const rows = new Map<string, Row>();
  for (const row of sources.results ?? [])
    rows.set(row.id, { ...row, kind: "Source" });
  for (const row of related.results ?? []) rows.set(row.id, row);
  rows.delete(value);
  return { center: doc.results?.[0], results: [...rows.values()] };
}
export function Library() {
  const [view, setView] = useState<View>({ action: "list", value: "" });
  const [data, setData] = useState<Data>({});
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [reviewed, setReviewed] = useState(false);
  const [wiki, setWiki] = useState("");
  const history = useRef<View[]>([]);
  const root = useRef<HTMLDivElement>(null);
  const current = useRef(0);
  const publishing = useRef(false);
  const { action, value, page = 1 } = view;
  const { results = [], text, preview } = data;
  async function load(next: View, remember = true, code?: string) {
    if (publishing.current || (next.action === "publish" && !code)) return;
    publishing.current = next.action === "publish";
    const id = ++current.current;
    if (remember && !["preview", "publish"].includes(action))
      history.current = [...history.current.slice(-30), view];
    if (next.action === "status") setWiki(next.value);
    setView(next);
    setBusy(true);
    setReviewed(false);
    setData({});
    setError("");
    root.current?.scrollTo(0, 0);
    try {
      const payload =
        next.action === "map"
          ? await connections(next.value)
          : await request(next, code);
      if (current.current === id) setData(payload);
    } catch {
      if (current.current === id)
        setError(
          next.action === "publish"
            ? "Publication unconfirmed. Check wiki status before requesting a new preview."
            : "Could not load this view. Check your linked account, connection and request.",
        );
    } finally {
      if (current.current === id) {
        publishing.current = false;
        setBusy(false);
      }
    }
  }
  useEffect(() => {
    void load({ action: "list", value: "" }, false);
    return () => {
      current.current++;
    };
  }, []);
  const go = (action: string, value = "", page = 1) =>
    void load({ action, value, page });
  const review = ["status", "proposals", "preview", "publish"].includes(action);
  const doc = action === "read" ? results[0] : undefined;
  const total = Number(/^Inbox \d+\/(\d+)/.exec(text ?? "")?.[1] ?? 1);
  const options = [
    ...new Set(
      (text ?? "")
        .split("\n")
        .flatMap((line) => /^## ([a-z0-9-]+) \//.exec(line)?.slice(1) ?? []),
    ),
  ];
  return (
    <div ref={root} className={styles.library}>
      <main>
        <header>
          <strong>Knowledge</strong>
          <form
            onSubmit={(e) => {
              e.preventDefault();
              go(
                "search",
                String(new FormData(e.currentTarget).get("query")).trim(),
              );
            }}
          >
            <input
              name="query"
              type="search"
              required
              maxLength={500}
              placeholder="Search all wikis"
              aria-label="Search all wikis"
            />
            <button>Search</button>
          </form>
        </header>
        <nav>
          {tabs.map(([key, label]) => (
            <button
              key={key}
              aria-pressed={key === action || (review && key === "proposals")}
              onClick={() => go(key)}
            >
              {label}
            </button>
          ))}
        </nav>
        <section>
          <button
            disabled={!history.current.length || publishing.current}
            onClick={() => void load(history.current.pop()!, false)}
          >
            ← Back
          </button>
          {!["preview", "publish"].includes(action) && (
            <button disabled={busy} onClick={() => void load(view, false)}>
              Refresh
            </button>
          )}
        </section>
        {action === "inbox" && (
          <form
            onSubmit={(e) => {
              e.preventDefault();
              go(
                "inbox",
                String(new FormData(e.currentTarget).get("folder")).trim(),
              );
            }}
          >
            <input
              name="folder"
              aria-label="Folder"
              placeholder="Folder or . for root"
              maxLength={160}
              defaultValue={value}
            />
            <button>Filter</button>
          </form>
        )}
        {review && action !== "preview" && (
          <section>
            <form
              onSubmit={(e) => {
                e.preventDefault();
                go("status", wiki);
              }}
            >
              <input
                value={wiki}
                onChange={(e) => setWiki(e.target.value)}
                placeholder="Wiki slug"
                aria-label="Wiki slug"
                required
                pattern="[a-z0-9][a-z0-9\-]{0,71}"
              />
              <button>Check status</button>
            </form>
            {action === "proposals" &&
              options.map((w) => (
                <button
                  key={w}
                  onClick={() => {
                    setWiki(w);
                    go("status", w);
                  }}
                >
                  {w}
                </button>
              ))}
            {action === "status" && wiki === value && !busy && !error && (
              <button onClick={() => go("preview", value)}>
                Preview all pending books in {value}
              </button>
            )}
          </section>
        )}
        {busy && (
          <p role="status">
            {action === "publish" ? "Publishing drafts…" : "Loading…"}
          </p>
        )}
        {error && <p role="alert">{error}</p>}
        {data.warnings?.map((w) => (
          <p key={w}>{w}</p>
        ))}
        {action === "list" && <h2>Collections</h2>}
        {value && action !== "inbox" && (
          <h2>{doc?.title ?? data.center?.title ?? value}</h2>
        )}
        {doc && (
          <>
            <small>
              {doc.wiki} · {doc.kind} · {doc.status}
            </small>
            <nav>
              <button onClick={() => go("pages", doc.wiki)}>Browse wiki</button>
              <button onClick={() => go("map", doc.id)}>Connection map</button>
              <button onClick={() => go("related", doc.id)}>
                Related pages
              </button>
              <button onClick={() => go("sources", doc.id)}>Sources</button>
            </nav>
            <Article body={doc.body ?? ""} />
            {doc.sources?.map((s, i) => (
              <button key={i} onClick={() => go("read", s.id)}>
                {s.locator || s.id}
              </button>
            ))}
          </>
        )}
        {data.results && !results.length && <p>No entries found.</p>}
        {data.center && (
          <Connections
            key={value}
            center={data.center}
            neighbors={results}
            open={go}
          />
        )}
        {!doc && !data.center && (
          <div className={styles.grid}>
            {results.map((r, i) => (
              <button
                key={i}
                onClick={() =>
                  action === "list" ? go("pages", r.wiki) : go("read", r.id)
                }
              >
                <small>
                  {[r.wiki, r.kind, r.status].filter(Boolean).join(" · ")}
                </small>
                <strong>{r.title}</strong>
                {r.excerpt || r.description || r.locators?.join(" · ")}
              </button>
            ))}
          </div>
        )}
        {text !== undefined && (
          <pre role={preview ? "alert" : undefined}>
            {text || (!preview ? "Nothing to report." : "")}
          </pre>
        )}
        {total > 1 && (
          <nav>
            <button
              disabled={page <= 1}
              onClick={() => go("inbox", value, page - 1)}
            >
              Previous
            </button>
            <button
              disabled={page >= total}
              onClick={() => go("inbox", value, page + 1)}
            >
              Next
            </button>
          </nav>
        )}
        {preview && (
          <>
            <h2>
              {preview.create ? "Create" : "Extend"} {value} ·{" "}
              {preview.books.length} books
            </h2>
            <ul>
              {preview.books.map((book, i) => (
                <li key={i}>{book}</li>
              ))}
            </ul>
            <p>
              Review all changes below. Approval expires after one hour or when
              another app preview replaces it.
            </p>
            <pre>
              {preview.diff.split("\n").map((line, i) => (
                <span
                  key={i}
                  className={
                    line.startsWith("+")
                      ? styles.add
                      : line.startsWith("-")
                        ? styles.remove
                        : undefined
                  }
                >
                  {line}
                  {"\n"}
                </span>
              ))}
            </pre>
            <label>
              <input
                type="checkbox"
                checked={reviewed}
                onChange={(e) => setReviewed(e.target.checked)}
              />{" "}
              I reviewed the full diff and any missing proposals.
            </label>
            <section>
              <button
                disabled={!reviewed}
                onClick={() => {
                  if (
                    window.confirm(
                      "Publish all " +
                        preview.books.length +
                        " reviewed books as drafts in " +
                        value +
                        "?",
                    )
                  )
                    void load(
                      { action: "publish", value },
                      false,
                      preview.code,
                    );
                }}
              >
                Approve and publish drafts in {value}
              </button>
              <button onClick={() => go("status", value)}>Leave pending</button>
            </section>
          </>
        )}
      </main>
    </div>
  );
}
