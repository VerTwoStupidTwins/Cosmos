-- The homelab's knowledge database ("homelab" on lugh's PostgreSQL): one database, a schema per domain, so
-- cross-domain joins stay plain SQL. The existing incidents and hosts databases stay where they are; this one is for
-- what the memory service and the indexed sources hold.
--   memory    — the truth: every point (item, topic, exchange) and every change to an item. Derived things can always
--               be rebuilt from it.
--   knowledge — what is derived: chunks of any source, their embeddings and keyword index, side by side with the
--               envelope describing where each chunk came from. Rebuildable; never the truth.
--   events    — headroom for a future spine (a time-ordered log of what happened); empty until something needs it.
--
-- Headroom, by design and not yet built: a typed links table (uri↔uri relations between sources) once sources need to
-- reference each other; a projection of Hermes's own memory items into knowledge.chunks ('hermes-memory' is already an
-- accepted source_type); analytical views over these tables. Incidents and hosts stay in their own databases — when
-- analysis needs them beside these rows, it gets them through postgres_fdw or a periodic projection, whichever the
-- query earns.

CREATE EXTENSION IF NOT EXISTS vector; -- pgvector. The column's typed dimension (and its HNSW index) is added by the service when it first embeds with a model, and rebuilt whenever the model changes — see Index::ensure in index.rs.

CREATE SCHEMA IF NOT EXISTS memory;
CREATE SCHEMA IF NOT EXISTS knowledge;
CREATE SCHEMA IF NOT EXISTS events;

-- The truth, ported one-for-one from the service's SQLite schema: same columns, same checks (the kind/status values
-- are validated in code, as before), timestamps now real types. links and tags are arrays rather than JSON text so
-- they can be indexed, joined and constrained when a need arises; the changes' before/after snapshots stay jsonb,
-- because a snapshot is whatever shape the item had.

CREATE TABLE memory.points (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    type TEXT NOT NULL CHECK (type IN ('exchange', 'topic', 'item')),
    kind TEXT,
    status TEXT,
    core BOOLEAN NOT NULL DEFAULT FALSE,
    retracted BOOLEAN NOT NULL DEFAULT FALSE,
    content TEXT NOT NULL,
    room TEXT,
    source_event TEXT, -- the Matrix event an exchange came from; one row per event
    links BIGINT[] NOT NULL DEFAULT '{}',
    tags TEXT[] NOT NULL DEFAULT '{}', -- labels such as where it came from ("campaign")
    nudged TIMESTAMPTZ, -- when a stale-thread nudge last showed this point
    created TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated TIMESTAMPTZ NOT NULL DEFAULT now(),
    version BIGINT NOT NULL DEFAULT 0, -- bumped on every change, so indexing an old version doesn't count
    indexed TEXT -- the embedding model it is indexed with; NULL: (re)index it
);
CREATE UNIQUE INDEX exchange_source ON memory.points (source_event) WHERE type = 'exchange';
CREATE INDEX points_room ON memory.points (type, room, id);

CREATE TABLE memory.changes (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    item BIGINT NOT NULL REFERENCES memory.points (id),
    action TEXT NOT NULL CHECK (action IN ('create', 'update', 'retract', 'restore')),
    before JSONB,
    after JSONB NOT NULL,
    origin TEXT NOT NULL,
    at TIMESTAMPTZ NOT NULL DEFAULT now(),
    undoes BIGINT REFERENCES memory.changes (id),
    undone_by BIGINT REFERENCES memory.changes (id),
    notice TEXT UNIQUE -- the Matrix event that announced it; NULL: not announced yet
);

CREATE TABLE memory.consolidated (room TEXT PRIMARY KEY, upto BIGINT NOT NULL);

-- The derived index. One table for every source — a new source is an adapter plus rows here, never a new service or
-- tooling change: the memory points, the vault sections, and (next) book sections all land in the same shape.
--   uri          canonical address of the chunk's source unit: memory://point/<id>, vault://<collection>/<path>…;
--                writers replace all chunks for one uri in a single transaction, so an out-of-date section can't
--                outlive its note.
--   title/heading/tags/meta  the envelope every chunk carries: what it is, where within its source it sits, its
--                labels, and whatever else that source wants to say (meta is the freeform escape hatch).
--   embedding    the vector, co-located with the text it came from — truth and index can't drift apart.
--   tsv          the keyword index over title and content; tsvector replaces Qdrant's BM25-sparse, and nabu's
--                reranker does the final ranking.
--   fingerprint/model  per-source bookkeeping so sync knows what changed and what was embedded with what; a model or
--                dimension change empties this table and everything is re-derived from truth.

CREATE TABLE knowledge.chunks (
    id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_type TEXT NOT NULL CHECK (source_type IN ('memory-point', 'vault-section', 'book-section', 'hermes-memory')),
    uri TEXT NOT NULL,
    title TEXT NOT NULL DEFAULT '',
    heading TEXT NOT NULL DEFAULT '', -- the section or heading path within the source unit
    content TEXT NOT NULL, -- the text that was embedded and is searched
    tags TEXT[] NOT NULL DEFAULT '{}',
    meta JSONB NOT NULL DEFAULT '{}',
    embedding vector, -- typed to the model's dimension when the index is ensured (Index::ensure), rebuilt on a model change
    tsv tsvector GENERATED ALWAYS AS (to_tsvector('english', coalesce(title, '') || ' ' || content)) STORED,
    fingerprint TEXT NOT NULL DEFAULT '',
    model TEXT NOT NULL DEFAULT '',
    created TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX chunks_uri ON knowledge.chunks (source_type, uri);
CREATE INDEX chunks_tsv ON knowledge.chunks USING gin (tsv);

-- What built the index: the embedding model and its dimension. A mismatch rebuilds knowledge.chunks from truth;
-- memory.points remember per point which model indexed them (points.indexed), so those re-embed themselves.

CREATE TABLE knowledge.index_meta (
    id BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (id),
    model TEXT NOT NULL DEFAULT '',
    dims INTEGER NOT NULL DEFAULT 0,
    updated TIMESTAMPTZ NOT NULL DEFAULT now()
);
