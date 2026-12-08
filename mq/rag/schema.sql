-- PostgreSQL + pgvector 768D Hybrid Schema for IBM MQ v10 Control Plane RAG
-- Model: gemini-embedding-001 (Matryoshka truncated to 768d, L2-normalized)
-- Combines 768D HNSW semantic cosine search + PostgreSQL tsvector full-text search
-- (for exact AMQ error codes, MQRC reason codes, and MQSC command syntax).

CREATE EXTENSION IF NOT EXISTS vector;

CREATE TABLE IF NOT EXISTS mq_docs_chunks (
    id              SERIAL PRIMARY KEY,
    source_file     TEXT NOT NULL,
    doc_domain      TEXT NOT NULL,
    doc_title       TEXT NOT NULL,
    page_num        INT NOT NULL,
    chunk_index     INT NOT NULL,
    content         TEXT NOT NULL,
    word_count      INT NOT NULL,
    mq_tags         TEXT[] NOT NULL DEFAULT '{}',
    embed_model     TEXT NOT NULL DEFAULT 'gemini-embedding-001',
    embedding       vector(768) NOT NULL,
    content_tsv     tsvector GENERATED ALWAYS AS (
                        to_tsvector('english', doc_domain || ' ' || doc_title || ' ' || content)
                    ) STORED,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    UNIQUE (source_file, chunk_index)
);

-- HNSW index for fast approximate nearest-neighbor 768D cosine search
CREATE INDEX IF NOT EXISTS mq_docs_chunks_embedding_hnsw_idx
    ON mq_docs_chunks USING hnsw (embedding vector_cosine_ops);

-- Full-text GIN index for exact AMQxxxx / MQRC / MQSC keyword hits
CREATE INDEX IF NOT EXISTS mq_docs_chunks_tsv_gin_idx
    ON mq_docs_chunks USING gin (content_tsv);

-- Metadata indexes for fast domain & tag filtering
CREATE INDEX IF NOT EXISTS mq_docs_chunks_domain_idx ON mq_docs_chunks (doc_domain);
CREATE INDEX IF NOT EXISTS mq_docs_chunks_tags_gin_idx ON mq_docs_chunks USING gin (mq_tags);

-- Audit log for Control Plane RAG queries
CREATE TABLE IF NOT EXISTS mq_query_log (
    id              SERIAL PRIMARY KEY,
    query_text      TEXT NOT NULL,
    filters         JSONB NOT NULL DEFAULT '{}',
    top_chunk_ids   INT[] NOT NULL,
    top_scores      DOUBLE PRECISION[] NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
