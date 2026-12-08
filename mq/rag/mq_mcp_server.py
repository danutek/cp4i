#!/usr/bin/env python3
"""Local Stdio MCP Server exposing the IBM MQ v10 768D Hybrid pgvector knowledge base.

Provides native tools to Antigravity CLI (`/plan` sessions) and any MCP-compatible
AI MQ Control Plane agent:
  - mq_docs_search   : 768D gemini-embedding-001 + PostgreSQL tsvector RRF hybrid search
  - mq_docs_get_page : Read full verbatim pages from any ingested IBM MQ v10 PDF
  - mq_docs_stats    : Inspect ingested manuals, domains, chunk counts, and available tags

Configure in ~/.gemini/config/mcp_config.json (see README.md).
"""

from __future__ import annotations

import logging
import os
import pathlib
import sys
from typing import Literal

# MCP stdio rule: NEVER write logs to stdout; stderr only.
logging.basicConfig(stream=sys.stderr, level=logging.INFO, format="[mq-mcp] %(levelname)s: %(message)s")
logger = logging.getLogger("mq-mcp")

RAG_DIR = pathlib.Path(__file__).resolve().parent
if str(RAG_DIR) not in sys.path:
    sys.path.insert(0, str(RAG_DIR))

from mcp.server.fastmcp import FastMCP
from mq_rag import DEFAULT_DB, get_gemini_client, hybrid_search

mcp = FastMCP(
    "mq-v10-docs",
    instructions=(
        "Local PostgreSQL + pgvector 768D hybrid knowledge base containing the official "
        "IBM MQ 10.0 PDF documentation manuals (administer, configure, container, develop, "
        "explorer, install, monitor, overview, plan, refadmin, refconfig, refdev, reference, "
        "scenarios, secure, techoview, troubleshoot). Use mq_docs_search to verify MQSC syntax, "
        "NativeHA/CRR, OpenShift QueueManager CRs, TLS/CHLAUTH security, and AMQ error codes, "
        "and mq_docs_get_page to read complete surrounding pages when needed."
    ),
)

_CACHED_CLIENT = None


def _get_client():
    global _CACHED_CLIENT
    if _CACHED_CLIENT is None:
        _CACHED_CLIENT = get_gemini_client()
    return _CACHED_CLIENT


def _db_url() -> str:
    return os.environ.get("MQ_DATABASE_URL", os.environ.get("DATABASE_URL", DEFAULT_DB))


@mcp.tool()
def mq_docs_search(
    query: str,
    top: int = 8,
    domain: str | None = None,
    tag: str | None = None,
    mode: Literal["hybrid", "vector", "keyword"] = "hybrid",
) -> str:
    """Search the IBM MQ 10.0 documentation stored in PostgreSQL pgvector (768D + full-text RRF).

    Args:
        query: Conceptual question, MQSC command, OpenShift CR field, or exact AMQ/MQRC error code.
        top: Number of top-ranked documentation passages to return (1-20, default 8).
        domain: Optional PDF domain filter (e.g. 'container', 'secure', 'refadmin', 'troubleshoot',
                'configure', 'administer', 'monitor', 'develop', 'plan', 'install', 'overview').
        tag: Optional MQ topic tag filter (e.g. 'nativeha', 'openshift', 'mqsc', 'tls', 'security',
             'cluster', 'amq_error', 'rest_api', 'monitor', 'pubsub', 'jms', 'rdqm', 'mft').
        mode: Retrieval mode — 'hybrid' (default, 768D Gemini vector + keyword RRF),
              'vector' (semantic only), or 'keyword' (exact PostgreSQL full-text only, offline).
    """
    top = max(1, min(20, int(top)))
    client = _get_client() if mode in ("hybrid", "vector") else None

    try:
        chunks = hybrid_search(
            query=query,
            db_url=_db_url(),
            top=top,
            domain=domain,
            tag=tag,
            mode=mode,
            client=client,
        )
    except Exception as exc:
        return f"Error querying IBM MQ v10 pgvector database: {exc}"

    if not chunks:
        return (
            f"No IBM MQ 10.0 documentation passages matched query={query!r} "
            f"(domain={domain!r}, tag={tag!r}, mode={mode!r}). "
            "Try removing domain/tag filters or calling mq_docs_stats() to verify loaded manuals."
        )

    out: list[str] = [
        f"### IBM MQ 10.0 Documentation Hits ({len(chunks)} results | mode={mode})\n"
    ]
    for i, c in enumerate(chunks, start=1):
        tags_str = ", ".join(c["mq_tags"]) if c["mq_tags"] else "none"
        out.append(
            f"#### [{i}] `{c['source_file']}` — Page {c['page_num']} "
            f"(domain: `{c['doc_domain']}`, cos={c['vector_sim']:.4f}, fts={c['fts_score']:.3f}, tags: {tags_str})\n"
            f"{c['content']}\n"
        )
    return "\n".join(out)


@mcp.tool()
def mq_docs_get_page(
    source_file: str,
    page_num: int,
    context_pages: int = 0,
) -> str:
    """Retrieve the full verbatim text of a specific IBM MQ 10.0 PDF page (plus optional adjacent pages).

    Args:
        source_file: Exact PDF filename (e.g. 'mq100.container.pdf', 'mq100.refadmin.pdf').
        page_num: 1-based page number from an mq_docs_search result.
        context_pages: Number of surrounding pages before & after page_num to include (0-2, default 0).
    """
    import psycopg

    ctx = max(0, min(2, int(context_pages)))
    p_min = max(1, int(page_num) - ctx)
    p_max = int(page_num) + ctx

    with psycopg.connect(_db_url(), autocommit=True) as conn:
        rows = conn.execute(
            """
            SELECT page_num, chunk_index, doc_title, content
            FROM mq_docs_chunks
            WHERE source_file = %s AND page_num BETWEEN %s AND %s
            ORDER BY page_num ASC, chunk_index ASC;
            """,
            (source_file, p_min, p_max),
        ).fetchall()

    if not rows:
        return f"No chunks found for {source_file} pages {p_min}..{p_max}."

    title = rows[0][2]
    out = [f"### `{source_file}` — {title} (Pages {p_min}–{p_max})\n"]
    cur_p = None
    for pno, cidx, _, content in rows:
        if pno != cur_p:
            out.append(f"\n#### Page {pno}")
            cur_p = pno
        out.append(content)
    return "\n\n".join(out)


@mcp.tool()
def mq_docs_stats() -> str:
    """Return coverage statistics of the local IBM MQ 10.0 pgvector database (PDFs, domains, chunks, tags)."""
    import psycopg

    with psycopg.connect(_db_url(), autocommit=True) as conn:
        exists = conn.execute("SELECT to_regclass('public.mq_docs_chunks');").fetchone()[0]
        if not exists:
            return "Table `mq_docs_chunks` does not exist yet. Run `ingest_mqdocs.py` first."

        rows = conn.execute(
            """
            SELECT source_file, doc_domain, COUNT(*) AS chunks,
                   COUNT(DISTINCT page_num) AS pages, SUM(word_count) AS words
            FROM mq_docs_chunks
            GROUP BY source_file, doc_domain
            ORDER BY source_file;
            """
        ).fetchall()

        tag_rows = conn.execute(
            """
            SELECT tag, COUNT(*) AS cnt
            FROM mq_docs_chunks, unnest(mq_tags) AS tag
            GROUP BY tag
            ORDER BY cnt DESC;
            """
        ).fetchall()

    if not rows:
        return "Table `mq_docs_chunks` is currently empty (0 chunks ingested). Run `ingest_mqdocs.py` to populate it."

    total_c = sum(r[2] for r in rows)
    total_p = sum(r[3] for r in rows)
    total_w = sum(r[4] for r in rows)

    lines = [
        f"### IBM MQ 10.0 pgvector Coverage ({len(rows)} PDFs | {total_c:,} chunks | {total_p:,} pages | {total_w:,} words)\n",
        "| PDF File | Domain | Chunks | Pages | Words |",
        "| :--- | :--- | ---: | ---: | ---: |",
    ]
    for sf, dom, nc, npg, nw in rows:
        lines.append(f"| `{sf}` | `{dom}` | {nc:,} | {npg:,} | {nw:,} |")

    if tag_rows:
        tag_summary = ", ".join(f"`{t}` ({cnt:,})" for t, cnt in tag_rows)
        lines.append(f"\n**Available `tag` filters:** {tag_summary}")

    return "\n".join(lines)


if __name__ == "__main__":
    mcp.run(transport="stdio")
