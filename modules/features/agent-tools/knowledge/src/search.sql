-- Limit candidates before sending text to the reranker. Exact pgvector search
-- avoids approximate filtering losses on these small, independently scoped wikis.
WITH candidates AS (
 SELECT s.*, d.doc, lower(d.doc->>'title')=lower($1) OR lower(d.id)=lower($1)
 OR EXISTS (SELECT FROM jsonb_array_elements_text(d.doc->'aliases') a WHERE lower(a)=lower($1)) AS exact
 FROM wiki.sections s JOIN wiki.documents d ON d.id=s.document
 WHERE ($2='' OR d.collection=$2) AND (NOT $3 OR d.doc->>'kind'='Source')
), lexical AS (
 SELECT id,row_number() OVER(ORDER BY exact DESC,ts_rank_cd(words,q) DESC,id) AS pos
 FROM candidates,websearch_to_tsquery('english',$4) q WHERE exact OR words @@ q
 ORDER BY pos LIMIT 50
), semantic AS (
 SELECT id,row_number() OVER(ORDER BY embedding <=> $5::text::vector,id) AS pos
 FROM candidates JOIN wiki.embeddings ON section=id
 WHERE $5::text IS NOT NULL AND model=$6 AND vector_dims(embedding)=vector_dims($5::text::vector)
 ORDER BY pos LIMIT 40
), neighbors AS (
 SELECT DISTINCT r.target FROM candidates seed JOIN wiki.relationships r ON r.id=seed.document
 WHERE seed.exact
), fused AS (
 SELECT c.*,coalesce(1.0::float8/(60+l.pos),0)+coalesce(1.0::float8/(60+s.pos),0) + CASE WHEN n.target IS NULL THEN 0 ELSE 0.025 END AS score
 FROM candidates c LEFT JOIN lexical l USING(id) LEFT JOIN semantic s USING(id)
 LEFT JOIN neighbors n ON n.target=c.document
 WHERE n.target IS NOT NULL OR l.pos IS NOT NULL OR s.pos IS NOT NULL
), best AS (
 SELECT DISTINCT ON(document) * FROM fused ORDER BY document,score DESC,id
)
-- Enrich hits with one-hop discovery without introducing out-of-scope passages.
SELECT doc-'body'-'related'-'aliases'-'tags',heading,body,exact,score,
 ARRAY(SELECT DISTINCT r.target FROM wiki.relationships r JOIN wiki.documents n ON n.id=r.target
       WHERE r.id=best.document AND ($2='' OR n.collection=$2) ORDER BY r.target LIMIT 4)
 FROM best
ORDER BY exact DESC,score DESC,id LIMIT 20
