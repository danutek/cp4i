#!/usr/bin/env python3
"""IBM MQ v10 AI Control Plane — 768D Hybrid RAG + Gemini 4 Neon CLI & Library.

Combines:
  1. 768-dimensional `gemini-embedding-001` (RETRIEVAL_QUERY, L2-normalized) cosine search
     via PostgreSQL `pgvector` HNSW index
  2. PostgreSQL `tsvector` full-text keyword search (exact AMQ error codes, MQRC, MQSC syntax)
  3. Reciprocal Rank Fusion (RRF) combining both signals
  4. Native `gemini-4-neon` synthesis grounded strictly in IBM MQ 10.0 documentation

Can be run as a CLI OR imported directly into an AI MQ Control Plane / MCP server:
    from mq_rag import hybrid_search, ask_mq_architect

Examples:
  python3 mq_rag.py stats
  python3 mq_rag.py search "AMQ9204E TLS handshake cipher mismatch" --domain troubleshoot
  python3 mq_rag.py ask "How do I configure a NativeHA queue manager with Cross-Region Replication on OpenShift?"
  python3 mq_rag.py --thinking medium ask "Give me the exact MQSC commands to lock down a SVRCONN channel with CHLAUTH and TLS 1.3."
"""

from __future__ import annotations

import argparse
import json
import math
import os
import pathlib
import sys
import time

DEFAULT_DB = os.environ.get("MQ_DATABASE_URL", os.environ.get("DATABASE_URL", "postgresql://localhost:5432/danutek"))
EMBED_MODEL = "gemini-embedding-001"
EMBED_DIM = 768
DEFAULT_LLM = os.environ.get("GEMINI_MODEL", "gemini-4-neon")
VALID_THINKING = ("low", "medium", "high", "xhigh")


def l2_normalize(vec: list[float]) -> list[float]:
    norm = math.sqrt(sum(v * v for v in vec))
    if norm < 1e-12:
        return [0.0] * len(vec)
    return [v / norm for v in vec]


def vec_to_pg_literal(vec: list[float]) -> str:
    return "[" + ",".join(f"{v:.6f}" for v in vec) + "]"


def snippet(text: str, limit: int = 160) -> str:
    clean = " ".join(text.split())
    return clean if len(clean) <= limit else clean[: limit - 1] + "…"


def get_gemini_client():
    api_key = os.environ.get("GEMINI_API_KEY") or os.environ.get("GOOGLE_API_KEY")
    if not api_key:
        raise SystemExit(
            "Missing GEMINI_API_KEY environment variable.\n"
            "Run: export GEMINI_API_KEY='your-key-here'"
        )
    from google import genai

    use_vertex = os.environ.get("GOOGLE_GENAI_USE_VERTEXAI", "").lower() in ("1", "true", "yes")
    return genai.Client(vertexai=use_vertex, api_key=api_key)


def embed_query_768(query: str, client=None) -> list[float]:
    from google.genai import types

    if client is None:
        client = get_gemini_client()
    resp = client.models.embed_content(
        model=EMBED_MODEL,
        contents=query,
        config=types.EmbedContentConfig(
            task_type="RETRIEVAL_QUERY",
            output_dimensionality=EMBED_DIM,
        ),
    )
    return l2_normalize(list(resp.embeddings[0].values))


def hybrid_search(
    query: str,
    db_url: str = DEFAULT_DB,
    top: int = 8,
    domain: str | None = None,
    tag: str | None = None,
    mode: str = "hybrid",
    rrf_k: int = 60,
    client=None,
) -> list[dict]:
    """Hybrid 768D pgvector + PostgreSQL full-text search using Reciprocal Rank Fusion (RRF).

    Returns a ranked list of dicts containing chunk metadata, content, vector_sim, fts_rank, and rrf_score.
    """
    import psycopg

    where: list[str] = []
    filter_params: list = []
    filters_meta: dict[str, str] = {"mode": mode}

    if domain:
        where.append("doc_domain = %s")
        filter_params.append(domain.lower())
        filters_meta["domain"] = domain.lower()
    if tag:
        where.append("%s = ANY(mq_tags)")
        filter_params.append(tag.lower())
        filters_meta["tag"] = tag.lower()

    where_sql = ("WHERE " + " AND ".join(where)) if where else ""
    pool_limit = max(30, top * 5)

    vec_hits: list[tuple] = []
    fts_hits: list[tuple] = []

    if mode in ("hybrid", "vector"):
        qvec = vec_to_pg_literal(embed_query_768(query, client=client))
        with psycopg.connect(db_url, autocommit=True) as conn:
            vec_hits = conn.execute(
                f"""
                SELECT id, source_file, doc_domain, doc_title, page_num, mq_tags, content,
                       1 - (embedding <=> %s::vector) AS cos_sim
                FROM mq_docs_chunks
                {where_sql}
                ORDER BY embedding <=> %s::vector ASC
                LIMIT %s;
                """,
                [qvec, *filter_params, qvec, pool_limit],
            ).fetchall()

    if mode in ("hybrid", "keyword"):
        fts_where = (where_sql + " AND " if where_sql else "WHERE ") + "content_tsv @@ websearch_to_tsquery('english', %s)"
        with psycopg.connect(db_url, autocommit=True) as conn:
            fts_hits = conn.execute(
                f"""
                SELECT id, source_file, doc_domain, doc_title, page_num, mq_tags, content,
                       ts_rank_cd(content_tsv, websearch_to_tsquery('english', %s)) AS fts_score
                FROM mq_docs_chunks
                {fts_where}
                ORDER BY fts_score DESC
                LIMIT %s;
                """,
                [query, *filter_params, query, pool_limit],
            ).fetchall()

    # Merge via Reciprocal Rank Fusion (RRF)
    merged: dict[int, dict] = {}
    for rank, r in enumerate(vec_hits, start=1):
        cid = r[0]
        rec = merged.setdefault(
            cid,
            {
                "id": cid,
                "source_file": r[1],
                "doc_domain": r[2],
                "doc_title": r[3],
                "page_num": r[4],
                "mq_tags": r[5],
                "content": r[6],
                "vector_sim": 0.0,
                "fts_score": 0.0,
                "rrf_score": 0.0,
            },
        )
        rec["vector_sim"] = float(r[7])
        rec["rrf_score"] += 1.0 / (rrf_k + rank)

    for rank, r in enumerate(fts_hits, start=1):
        cid = r[0]
        rec = merged.setdefault(
            cid,
            {
                "id": cid,
                "source_file": r[1],
                "doc_domain": r[2],
                "doc_title": r[3],
                "page_num": r[4],
                "mq_tags": r[5],
                "content": r[6],
                "vector_sim": 0.0,
                "fts_score": 0.0,
                "rrf_score": 0.0,
            },
        )
        rec["fts_score"] = float(r[7])
        # Slightly boost exact keyword matches (AMQ error codes & MQSC keywords)
        rec["rrf_score"] += 0.85 / (rrf_k + rank)

    ranked = sorted(merged.values(), key=lambda x: x["rrf_score"], reverse=True)[:top]

    if ranked:
        with psycopg.connect(db_url, autocommit=True) as conn:
            conn.execute(
                "INSERT INTO mq_query_log (query_text, filters, top_chunk_ids, top_scores) VALUES (%s, %s::jsonb, %s, %s);",
                (query, json.dumps(filters_meta), [r["id"] for r in ranked], [r["rrf_score"] for r in ranked]),
            )

    return ranked


def ask_mq_architect(
    query: str,
    db_url: str = DEFAULT_DB,
    top: int = 8,
    domain: str | None = None,
    tag: str | None = None,
    mode: str = "hybrid",
    model: str = DEFAULT_LLM,
    thinking_level: str = "high",
    include_thoughts: bool = False,
    temperature: float = 0.2,
    max_output_tokens: int = 16384,
) -> dict:
    """Retrieve grounded IBM MQ v10 passages and synthesize an operational control-plane answer via Gemini 4 Neon."""
    from google.genai import types

    client = get_gemini_client()
    chunks = hybrid_search(query, db_url=db_url, top=top, domain=domain, tag=tag, mode=mode, client=client)

    evidence = "\n\n".join(
        f"[{i}] ({c['source_file']} p.{c['page_num']}, domain={c['doc_domain']}, "
        f"cos={c['vector_sim']:.4f}, fts={c['fts_score']:.3f})\n{c['content']}"
        for i, c in enumerate(chunks, start=1)
    )

    sys_inst = (
        "You are an IBM MQ 10.0 Principal Architect and AI Control Plane engineer. "
        "Answer strictly from the provided IBM MQ 10.0 documentation excerpts. "
        "Cite sources inline as [1], [2], etc. (including filename & page when helpful). "
        "When giving operational instructions, emit exact, syntax-accurate MQSC, CLI (`crtmqm`, `runmqsc`, `runmqakm`), "
        "REST API, or OpenShift `QueueManager` YAML snippets supported by the excerpts. "
        "If an exact parameter or flag is not present in the retrieved excerpts, explicitly say so rather than guessing."
    )
    prompt = f"IBM MQ 10.0 DOCUMENTATION EXCERPTS:\n\n{evidence}\n\nCONTROL PLANE QUESTION:\n{query}"

    t0 = time.perf_counter()
    resp = client.models.generate_content(
        model=model,
        contents=prompt,
        config=types.GenerateContentConfig(
            system_instruction=sys_inst,
            thinking_config=types.ThinkingConfig(
                thinking_level=thinking_level,
                include_thoughts=include_thoughts,
            ),
            temperature=temperature,
            max_output_tokens=max_output_tokens,
        ),
    )
    elapsed = time.perf_counter() - t0

    thoughts_parts, answer_parts = [], []
    if resp.candidates and resp.candidates[0].content and resp.candidates[0].content.parts:
        for part in resp.candidates[0].content.parts:
            txt = getattr(part, "text", None)
            if not txt:
                continue
            if getattr(part, "thought", False):
                thoughts_parts.append(txt)
            else:
                answer_parts.append(txt)

    usage = getattr(resp, "usage_metadata", None)
    return {
        "chunks": chunks,
        "answer": "".join(answer_parts).strip() or (resp.text or "").strip(),
        "thoughts": "\n".join(thoughts_parts).strip() or None,
        "stats": {
            "elapsed_s": elapsed,
            "prompt_tokens": getattr(usage, "prompt_token_count", None) if usage else None,
            "thought_tokens": getattr(usage, "thoughts_token_count", None) if usage else None,
            "output_tokens": getattr(usage, "candidates_token_count", None) if usage else None,
        },
    }


def print_hits(chunks: list[dict]) -> None:
    print("┌─ IBM MQ v10 768D HYBRID RETRIEVAL (pgvector + tsvector RRF) " + "─" * 19)
    for i, c in enumerate(chunks, start=1):
        tags = ",".join(c["mq_tags"][:4])
        print(
            f"│ {i}. {c['source_file']} p.{c['page_num']} [{c['doc_domain']}] "
            f"(cos={c['vector_sim']:.4f}, fts={c['fts_score']:.3f}, id={c['id']})"
            + (f" tags={tags}" if tags else "")
        )
        print(f"│    {snippet(c['content'], 118)}")
    print("└" + "─" * 80 + "\n")


def cmd_stats(args: argparse.Namespace) -> None:
    import psycopg

    with psycopg.connect(args.db, autocommit=True) as conn:
        exists = conn.execute("SELECT to_regclass('public.mq_docs_chunks');").fetchone()[0]
        if not exists:
            print("Table 'mq_docs_chunks' does not exist yet. Run `python3 ingest_mqdocs.py` first.")
            return
        rows = conn.execute(
            """
            SELECT source_file, doc_domain, COUNT(*) AS chunks,
                   COUNT(DISTINCT page_num) AS pages, SUM(word_count) AS words
            FROM mq_docs_chunks
            GROUP BY source_file, doc_domain
            ORDER BY source_file;
            """
        ).fetchall()
        total_c = sum(r[2] for r in rows)
        total_p = sum(r[3] for r in rows)
        total_w = sum(r[4] for r in rows)
        print(f"\nIBM MQ v10 pgvector Knowledge Base ({len(rows)} PDFs | {total_c:,} chunks | {total_p:,} pages | {total_w:,} words)\n")
        print(f"  {'PDF FILE':<28} {'DOMAIN':<14} {'CHUNKS':>7} {'PAGES':>6} {'WORDS':>10}")
        print("  " + "-" * 70)
        for sf, dom, nc, npg, nw in rows:
            print(f"  {sf:<28} {dom:<14} {nc:>7,} {npg:>6,} {nw:>10,}")


def cmd_search(args: argparse.Namespace) -> None:
    chunks = hybrid_search(
        args.query,
        db_url=args.db,
        top=args.top,
        domain=args.domain,
        tag=args.tag,
        mode=args.mode,
    )
    if not chunks:
        raise SystemExit("No matching IBM MQ v10 documentation chunks found.")
    print_hits(chunks)


def cmd_ask(args: argparse.Namespace) -> None:
    res = ask_mq_architect(
        args.query,
        db_url=args.db,
        top=args.top,
        domain=args.domain,
        tag=args.tag,
        mode=args.mode,
        model=args.model,
        thinking_level=args.thinking,
        include_thoughts=args.show_thinking,
        temperature=args.temperature,
    )
    if not res["chunks"]:
        raise SystemExit("No matching IBM MQ v10 documentation chunks found.")
    print_hits(res["chunks"])
    if args.show_thinking and res["thoughts"]:
        print("┌─ GEMINI 4 NEON THOUGHT SUMMARY " + "─" * 48)
        print(res["thoughts"])
        print("└" + "─" * 80 + "\n")
    print(res["answer"])
    s = res["stats"]
    print(
        f"\n[neon: {s['elapsed_s']:.2f}s | prompt={s['prompt_tokens']} | "
        f"thoughts={s['thought_tokens']} | output={s['output_tokens']}]"
    )


def main() -> None:
    p = argparse.ArgumentParser(description="IBM MQ v10 Control Plane 768D Hybrid RAG + Gemini 4 Neon CLI.")
    p.add_argument("--db", default=DEFAULT_DB, help=f"PostgreSQL URL (default: {DEFAULT_DB}).")
    p.add_argument("--model", default=DEFAULT_LLM, help=f"Gemini model ID (default: {DEFAULT_LLM}).")
    p.add_argument("--thinking", choices=VALID_THINKING, default="high", help="Neon thinking_level (default: high).")
    p.add_argument("--temperature", type=float, default=0.2, help="Sampling temperature (default: 0.2).")
    p.add_argument("--show-thinking", action="store_true", help="Print Gemini 4 Neon thought summary.")

    sub = p.add_subparsers(dest="cmd", required=True)

    sp_st = sub.add_parser("stats", help="Show ingested IBM MQ v10 PDF counts in pgvector.")
    sp_st.set_defaults(func=cmd_stats)

    sp_s = sub.add_parser("search", help="Run 768D hybrid semantic + keyword search over MQ v10 docs.")
    sp_s.add_argument("query", help="Search query (conceptual or exact AMQ error code / MQSC command).")
    sp_s.add_argument("--top", type=int, default=8, help="Number of hits to return (default: 8).")
    sp_s.add_argument("--domain", default=None, help="Filter by PDF domain (e.g., container, secure, refadmin, troubleshoot).")
    sp_s.add_argument("--tag", default=None, help="Filter by MQ tag (e.g., nativeha, mqsc, tls, openshift, amq_error).")
    sp_s.add_argument("--mode", choices=["hybrid", "vector", "keyword"], default="hybrid", help="Retrieval mode (default: hybrid).")
    sp_s.set_defaults(func=cmd_search)

    sp_a = sub.add_parser("ask", help="Retrieve IBM MQ v10 docs and answer via Gemini 4 Neon.")
    sp_a.add_argument("query", help="Operational / architectural MQ v10 question.")
    sp_a.add_argument("--top", type=int, default=8, help="Number of chunks to pass to Neon (default: 8).")
    sp_a.add_argument("--domain", default=None, help="Filter by PDF domain.")
    sp_a.add_argument("--tag", default=None, help="Filter by MQ tag.")
    sp_a.add_argument("--mode", choices=["hybrid", "vector", "keyword"], default="hybrid", help="Retrieval mode (default: hybrid).")
    sp_a.set_defaults(func=cmd_ask)

    args = p.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
