# IBM MQ v10 AI Control Plane — 768D `pgvector` RAG Toolkit

Builds a dedicated **768-dimensional** (`gemini-embedding-001` Matryoshka, L2-normalized) + **full-text `tsvector`** hybrid RAG knowledge base in PostgreSQL (`mq_docs_chunks`) over all 17 official IBM MQ v10 PDF manuals (`87 MB`), paired with **`gemini-4-neon`** for operational control-plane reasoning.

## Files
* **`schema.sql`** — Creates isolated `mq_docs_chunks` (`vector(768)` + HNSW cosine index + `tsvector` GIN full-text index + `doc_domain` & `mq_tags` indexes) and `mq_query_log`.
* **`ingest_mqdocs.py`** — Resumable PDF parser & batched `gemini-embedding-001` (`768d`, `RETRIEVAL_DOCUMENT`) ingester. Filters out Table-of-Contents dot-leader pages and IBM page-header boilerplate, commits every 250 chunks so huge PDFs resume mid-file cleanly, and supports exporting JSONL for Google's Async Batch Embeddings API.
* **`mq_rag.py`** — Hybrid Reciprocal Rank Fusion (768D semantic + exact `AMQxxxx` / MQSC keyword) CLI and importable Python library (`hybrid_search`, `ask_mq_architect`) ready to plug into a FastAPI control plane or MCP server.
* **`mq_mcp_server.py`** — Local Stdio MCP Server exposing `mq_docs_search`, `mq_docs_get_page`, and `mq_docs_stats` directly to Antigravity CLI (`/plan` sessions) and any MCP-compatible agent via `~/.gemini/config/mcp_config.json`.

## Quickstart

```bash
export GEMINI_API_KEY="your-google-ai-studio-key"
export MQ_DATABASE_URL="postgresql://localhost:5432/danutek"

cd /Users/danutek/Documents/GitHub/cp4i/mq/rag

# 1. Dry-run (0 API calls): inspect exact page, chunk, and token counts across all 17 PDFs
python3 ingest_mqdocs.py --dry-run

# 2. Test live ingestion on one compact manual first (e.g., containers/NativeHA)
python3 ingest_mqdocs.py --only mq100.container.pdf

# 3. Ingest all 17 manuals (automatically skips already-ingested chunks if interrupted!)
python3 ingest_mqdocs.py

# 4. Check knowledge base coverage
python3 mq_rag.py stats

# 5. Hybrid search (768D semantic + exact keyword RRF)
python3 mq_rag.py search "AMQ9204E TLS handshake cipher mismatch" --domain troubleshoot
python3 mq_rag.py search "NativeHA Cross-Region Replication OpenShift" --tag nativeha

# 6. Ask Gemini 4 Neon grounded strictly in IBM MQ v10 documentation
python3 mq_rag.py --thinking high ask "Give me the exact OpenShift QueueManager YAML and verification steps for a NativeHA queue manager with TLS."
```
