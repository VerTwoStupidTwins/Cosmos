-- Only the indexer owns these objects. Model changes here never clear personal memory.
CREATE TABLE IF NOT EXISTS wiki.collections (name text PRIMARY KEY,title text NOT NULL);
CREATE TABLE IF NOT EXISTS wiki.documents (
 id text PRIMARY KEY, collection text REFERENCES wiki.collections ON DELETE CASCADE,
 fingerprint text NOT NULL, doc jsonb NOT NULL
);
CREATE TABLE IF NOT EXISTS wiki.sections (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 document text REFERENCES wiki.documents ON DELETE CASCADE,
 heading text NOT NULL, body text NOT NULL, labels text NOT NULL,
 words tsvector GENERATED ALWAYS AS (
   setweight(to_tsvector('english',labels),'A') ||
   setweight(to_tsvector('english',heading),'B') ||
   setweight(to_tsvector('english',body),'C')
 ) STORED
);
CREATE INDEX IF NOT EXISTS wiki_terms ON wiki.sections USING gin(words);
CREATE TABLE IF NOT EXISTS wiki.embeddings (
 section bigint PRIMARY KEY REFERENCES wiki.sections ON DELETE CASCADE,
 model text NOT NULL, embedding vector NOT NULL
);
CREATE TABLE IF NOT EXISTS wiki.index_state (
 singleton boolean PRIMARY KEY CHECK(singleton), revision text NOT NULL, indexed_at timestamptz DEFAULT now()
);
-- Views keep the graph and bibliographic edges consistent with each document replacement.
CREATE OR REPLACE VIEW wiki.relationships AS
 SELECT id, jsonb_array_elements_text(doc->'related') AS target FROM wiki.documents;
CREATE OR REPLACE VIEW wiki.citations AS
 SELECT id, jsonb_array_elements(doc->'sources') AS source FROM wiki.documents;
CREATE OR REPLACE VIEW wiki.aliases AS
 SELECT id, jsonb_array_elements_text(doc->'aliases') AS alias FROM wiki.documents;
