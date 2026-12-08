#!/usr/bin/env python3
"""Resumable 768D Gemini Embeddings (gemini-embedding-001) PDF ingester for IBM MQ v10 docs.

Parses the IBM MQ v10 PDF manuals in /Users/danutek/Documents/GitHub/cp4i/mq/documentation,
filters out noisy TOC/index dot-leader pages, chunks cleanly with overlap, embeds using
Google's `gemini-embedding-001` (Matryoshka 768d, L2-normalized), and upserts into
PostgreSQL `mq_docs_chunks` (`vector(768)` + HNSW + full-text `tsvector`).

Resumable by design: skips any `(source_file, chunk_index)` already present in Postgres,
commits per PDF file, and retries transient/rate-limit errors with exponential backoff.

Examples:
  # 1. Dry-run first (0 API calls): inspect page/chunk/token estimates across all 17 PDFs
  python3 ingest_mqdocs.py --dry-run

  # 2. Test live ingestion on a single smaller PDF first (e.g., overview or container)
  python3 ingest_mqdocs.py --only mq100.overview.pdf

  # 3. Ingest all 17 IBM MQ v10 PDFs (resumes automatically if interrupted!)
  python3 ingest_mqdocs.py

  # 4. Optional: export JSONL for Google's async Batch Embeddings API (50% lower cost)
  python3 ingest_mqdocs.py --export-batch-jsonl mq100_embed_batch.jsonl
"""

from __future__ import annotations

import argparse
import json
import math
import os
import pathlib
import re
import sys
import time
from dataclasses import dataclass

RAG_DIR = pathlib.Path(__file__).resolve().parent
DEFAULT_DOCS_DIR = pathlib.Path("/Users/danutek/Documents/GitHub/cp4i/mq/documentation")
DEFAULT_DB = os.environ.get("MQ_DATABASE_URL", os.environ.get("DATABASE_URL", "postgresql://localhost:5432/danutek"))
EMBED_MODEL = "gemini-embedding-001"
EMBED_DIM = 768

MQ_TAG_PATTERNS: dict[str, str] = {
    "nativeha": r"\bnative\s*ha\b|\bcrr\b|cross-region\s+replication",
    "rdqm": r"\brdqm\b|replicated\s+data\s+queue\s+manager",
    "openshift": r"\bopenshift\b|\bkubernetes\b|\boperator\b|\bqueuemanager\b|\bhelm\b|\bcp4i\b",
    "mqsc": r"\brunmqsc\b|\bdefine\s+q|\balter\s+qmgr\b|\bdisplay\s+q|\bset\s+chlauth\b|\bset\s+authrec\b",
    "tls": r"\btls\b|\bssl\b|\bcipherspec\b|\bkey\s+repository\b|\brunmqakm\b|\bcertificate\b",
    "security": r"\bchlauth\b|\bconnauth\b|\bauthinfo\b|\bams\b|advanced\s+message\s+security|\boam\b",
    "cluster": r"\buniform\s+cluster\b|\bclusrcvr\b|\bclussdr\b|\bfull\s+repository\b|\bqmgr\s+cluster\b",
    "amq_error": r"\bamq\d{4}[eiw]?\b|\bmqrc_[a-z0-9_]+\b|\breason\s+code\s+2\d{3}\b",
    "rest_api": r"\bmqweb\b|\brest\s+api\b|\badministrative\s+rest\b|\bmessaging\s+rest\b",
    "monitor": r"\bprometheus\b|\bopentelemetry\b|\baccounting\b|\bstatistics\b|\bevent\s+queue\b",
    "pubsub": r"\bpublish/subscribe\b|\bdefine\s+topic\b|\bdefine\s+sub\b|\bsubscription\b",
    "jms": r"\bjms\b|\bjakarta\s+messaging\b|\bjndi\b|\bclient\s+channel\s+definition\b|\bccdt\b",
    "mft": r"\bmft\b|managed\s+file\s+transfer|\bfte\b",
}

BOILERPLATE_LINE_RE = re.compile(
    r"^(?:"
    r"IBM\s+MQ\s+10\.0(?:\.\d+)?\s*$|"
    r"©\s*Copyright\s+IBM\s+Corp.*$|"
    r"\d+\s+IBM\s+MQ\s*:.*$|"
    r"IBM\s+MQ\s*:.*\s+\d+\s*$|"
    r"Chapter\s+\d+\.\s*$|"
    r"vi+\s*$|\d+\s*$"
    r")",
    re.IGNORECASE,
)


@dataclass
class MQChunk:
    source_file: str
    doc_domain: str
    doc_title: str
    page_num: int
    chunk_index: int
    content: str
    word_count: int
    mq_tags: list[str]


def l2_normalize(vec: list[float]) -> list[float]:
    norm = math.sqrt(sum(v * v for v in vec))
    if norm < 1e-12:
        return [0.0] * len(vec)
    return [v / norm for v in vec]


def vec_to_pg_literal(vec: list[float]) -> str:
    return "[" + ",".join(f"{v:.6f}" for v in vec) + "]"


def infer_domain(filename: str) -> str:
    m = re.match(r"^mq\d+\.([a-z0-9_-]+)\.pdf$", filename.lower())
    return m.group(1) if m else pathlib.Path(filename).stem.lower()


def detect_mq_tags(text: str) -> list[str]:
    lower = text.lower()
    return sorted(tag for tag, pat in MQ_TAG_PATTERNS.items() if re.search(pat, lower))


def is_toc_or_index_page(text: str) -> bool:
    """Filter out Table-of-Contents dot-leader pages and dense back-of-book index pages."""
    lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
    if not lines:
        return True
    dot_leader_lines = sum(1 for ln in lines if re.search(r"\.{4,}\s*\d+\s*$", ln))
    if dot_leader_lines >= 5 or (len(lines) >= 4 and dot_leader_lines / len(lines) > 0.30):
        return True
    # Detect back-of-book index pages: high share of short "term, 123, 456" lines
    index_like = sum(1 for ln in lines if re.search(r",\s*\d+(?:,\s*\d+)*\s*$", ln) and len(ln) < 75)
    if len(lines) >= 12 and index_like / len(lines) > 0.45:
        return True
    return False


def clean_pdf_page(raw: str) -> str:
    # Rejoin hyphenated line wraps cleanly
    text = re.sub(r"([A-Za-z])-\s*\n\s*([a-z])", r"\1\2", raw)
    cleaned_lines = []
    for ln in text.splitlines():
        s = re.sub(r"[ \t]+", " ", ln).strip()
        if not s or BOILERPLATE_LINE_RE.match(s):
            continue
        cleaned_lines.append(s)
    return "\n".join(cleaned_lines).strip()


def chunk_page_text(text: str, max_words: int = 260, overlap: int = 40) -> list[str]:
    words = text.split()
    if len(words) < 20:
        return []
    if len(words) <= max_words:
        return [" ".join(words)]
    out: list[str] = []
    step = max(40, max_words - overlap)
    for i in range(0, len(words), step):
        piece = words[i : i + max_words]
        if len(piece) >= 25 or not out:
            out.append(" ".join(piece))
        if i + max_words >= len(words):
            break
    return out


def parse_pdf(path: pathlib.Path, max_words: int = 260, overlap: int = 40) -> tuple[list[MQChunk], int, int]:
    from pypdf import PdfReader

    reader = PdfReader(str(path))
    domain = infer_domain(path.name)
    title = f"IBM MQ 10.0 — {domain.capitalize()}"
    if reader.metadata and reader.metadata.title:
        mt = str(reader.metadata.title).strip()
        if len(mt) >= 4:
            title = mt

    chunks: list[MQChunk] = []
    c_idx = 0
    skipped_pages = 0
    total_pages = len(reader.pages)

    for pno, page in enumerate(reader.pages, start=1):
        try:
            raw = page.extract_text() or ""
        except Exception:
            skipped_pages += 1
            continue
        if is_toc_or_index_page(raw):
            skipped_pages += 1
            continue
        cleaned = clean_pdf_page(raw)
        pieces = chunk_page_text(cleaned, max_words=max_words, overlap=overlap)
        if not pieces:
            skipped_pages += 1
            continue
        for piece in pieces:
            chunks.append(
                MQChunk(
                    source_file=path.name,
                    doc_domain=domain,
                    doc_title=title,
                    page_num=pno,
                    chunk_index=c_idx,
                    content=piece,
                    word_count=len(piece.split()),
                    mq_tags=detect_mq_tags(piece),
                )
            )
            c_idx += 1

    return chunks, total_pages, skipped_pages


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


def embed_batch_with_retry(client, texts: list[str], max_retries: int = 6) -> list[list[float]]:
    from google.genai import types

    cfg = types.EmbedContentConfig(
        task_type="RETRIEVAL_DOCUMENT",
        output_dimensionality=EMBED_DIM,
    )
    delay = 2.0
    for attempt in range(1, max_retries + 1):
        try:
            resp = client.models.embed_content(
                model=EMBED_MODEL,
                contents=texts,
                config=cfg,
            )
            return [l2_normalize(list(e.values)) for e in resp.embeddings]
        except Exception as exc:
            if attempt == max_retries:
                raise
            print(f"    [retry {attempt}/{max_retries}] API error ({exc}); sleeping {delay:.1f}s...", file=sys.stderr)
            time.sleep(delay)
            delay = min(60.0, delay * 2.0)
    raise RuntimeError("Unreachable")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Resumable 768D gemini-embedding-001 PDF ingester for IBM MQ v10 documentation."
    )
    parser.add_argument("--docs-dir", default=str(DEFAULT_DOCS_DIR), help=f"Folder of MQ PDFs (default: {DEFAULT_DOCS_DIR}).")
    parser.add_argument("--only", nargs="*", default=None, help="Optional list of specific PDF filenames to ingest.")
    parser.add_argument("--db", default=DEFAULT_DB, help=f"PostgreSQL connection URL (default: {DEFAULT_DB}).")
    parser.add_argument("--max-words", type=int, default=260, help="Target max words per chunk (default: 260).")
    parser.add_argument("--overlap", type=int, default=40, help="Word overlap between chunks (default: 40).")
    parser.add_argument("--batch-size", type=int, default=50, help="Texts per Gemini embed_content call (default: 50, max 100).")
    parser.add_argument("--sleep", type=float, default=0.15, help="Polite pause in seconds between API batches (default: 0.15).")
    parser.add_argument("--dry-run", action="store_true", help="Parse PDFs and report counts/token estimates without calling Gemini or Postgres.")
    parser.add_argument("--force", action="store_true", help="Re-embed chunks even if already stored in Postgres.")
    parser.add_argument("--export-batch-jsonl", default=None, help="Export chunks to a Gemini Async Batch Embeddings JSONL file instead of live API calls.")
    args = parser.parse_args()

    docs_dir = pathlib.Path(args.docs_dir).expanduser().resolve()
    if not docs_dir.exists():
        raise SystemExit(f"Docs directory not found: {docs_dir}")

    pdfs = sorted(p for p in docs_dir.glob("*.pdf") if p.is_file())
    if args.only:
        wanted = set(args.only)
        pdfs = [p for p in pdfs if p.name in wanted]
    if not pdfs:
        raise SystemExit("No matching PDF files found.")

    print(f"Found {len(pdfs)} IBM MQ PDFs in {docs_dir}\n")

    if args.dry_run or args.export_batch_jsonl:
        total_chunks = 0
        total_words = 0
        total_pages = 0
        total_skipped = 0
        all_chunks: list[MQChunk] = []
        t0 = time.perf_counter()

        print(f"  {'PDF FILE':<28} {'PAGES':>6} {'SKIP':>5} {'CHUNKS':>7} {'WORDS':>9}")
        print("  " + "-" * 60)
        for pdf in pdfs:
            cs, n_pg, n_sk = parse_pdf(pdf, max_words=args.max_words, overlap=args.overlap)
            w = sum(c.word_count for c in cs)
            total_chunks += len(cs)
            total_words += w
            total_pages += n_pg
            total_skipped += n_sk
            print(f"  {pdf.name:<28} {n_pg:>6} {n_sk:>5} {len(cs):>7} {w:>9,}")
            if args.export_batch_jsonl:
                all_chunks.extend(cs)

        est_tokens = int(total_words * 1.38)
        est_batches = math.ceil(total_chunks / max(1, args.batch_size))
        print("  " + "-" * 60)
        print(f"  {'TOTAL':<28} {total_pages:>6} {total_skipped:>5} {total_chunks:>7,} {total_words:>9,}")
        print(
            f"\nParsed in {time.perf_counter() - t0:.1f}s | Est. ~{est_tokens:,} tokens | "
            f"~{est_batches} API batches (batch_size={args.batch_size})"
        )

        if args.export_batch_jsonl:
            out_path = pathlib.Path(args.export_batch_jsonl).expanduser().resolve()
            with out_path.open("w", encoding="utf-8") as fh:
                for c in all_chunks:
                    embed_text = f"{c.doc_title} (p.{c.page_num})\n\n{c.content}"
                    rec = {
                        "key": f"{c.source_file}::{c.chunk_index}",
                        "request": {
                            "content": {"parts": [{"text": embed_text}]},
                            "embed_content_config": {
                                "output_dimensionality": EMBED_DIM,
                                "task_type": "RETRIEVAL_DOCUMENT",
                            },
                        },
                    }
                    fh.write(json.dumps(rec) + "\n")
            print(f"Exported {len(all_chunks):,} batch requests -> {out_path}")
        return

    # Live resumable ingestion into PostgreSQL + pgvector (768d)
    import psycopg

    client = get_gemini_client()
    schema_sql = (RAG_DIR / "schema.sql").read_text(encoding="utf-8")

    with psycopg.connect(args.db, autocommit=True) as conn:
        conn.execute(schema_sql)

        upsert_sql = """
            INSERT INTO mq_docs_chunks (
                source_file, doc_domain, doc_title, page_num, chunk_index,
                content, word_count, mq_tags, embed_model, embedding
            )
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s::vector)
            ON CONFLICT (source_file, chunk_index) DO UPDATE SET
                doc_domain  = EXCLUDED.doc_domain,
                doc_title   = EXCLUDED.doc_title,
                page_num    = EXCLUDED.page_num,
                content     = EXCLUDED.content,
                word_count  = EXCLUDED.word_count,
                mq_tags     = EXCLUDED.mq_tags,
                embed_model = EXCLUDED.embed_model,
                embedding   = EXCLUDED.embedding;
        """

        t_all = time.perf_counter()
        grand_inserted = 0

        for idx_p, pdf in enumerate(pdfs, start=1):
            t_pdf = time.perf_counter()
            chunks, n_pg, n_sk = parse_pdf(pdf, max_words=args.max_words, overlap=args.overlap)

            existing_idxs: set[int] = set()
            if not args.force:
                rows = conn.execute(
                    "SELECT chunk_index FROM mq_docs_chunks WHERE source_file = %s;",
                    (pdf.name,),
                ).fetchall()
                existing_idxs = {r[0] for r in rows}

            pending = [c for c in chunks if c.chunk_index not in existing_idxs]
            if not pending:
                print(f"[{idx_p:02d}/{len(pdfs):02d}] {pdf.name:<26} — already ingested ({len(chunks)} chunks, skipped)")
                continue

            print(
                f"[{idx_p:02d}/{len(pdfs):02d}] {pdf.name:<26} — embedding {len(pending)}/{len(chunks)} chunks "
                f"({n_pg} pages, {n_sk} TOC/empty skipped)..."
            )

            embed_inputs = [f"{c.doc_title} (p.{c.page_num})\n\n{c.content}" for c in pending]
            batch_rows = []
            for b_start in range(0, len(pending), args.batch_size):
                b_chunks = pending[b_start : b_start + args.batch_size]
                b_texts = embed_inputs[b_start : b_start + args.batch_size]
                vecs = embed_batch_with_retry(client, b_texts)
                for c, vec in zip(b_chunks, vecs):
                    batch_rows.append(
                        (
                            c.source_file,
                            c.doc_domain,
                            c.doc_title,
                            c.page_num,
                            c.chunk_index,
                            c.content,
                            c.word_count,
                            c.mq_tags,
                            EMBED_MODEL,
                            vec_to_pg_literal(vec),
                        )
                    )
                # Commit every 250 rows so even a huge 15MB PDF is mid-file resumable!
                if len(batch_rows) >= 250:
                    with conn.cursor() as cur:
                        cur.executemany(upsert_sql, batch_rows)
                    grand_inserted += len(batch_rows)
                    batch_rows.clear()
                    done_now = min(len(pending), b_start + args.batch_size)
                    print(f"    committed {done_now}/{len(pending)} chunks ({time.perf_counter() - t_pdf:.1f}s)")
                if args.sleep > 0:
                    time.sleep(args.sleep)

            if batch_rows:
                with conn.cursor() as cur:
                    cur.executemany(upsert_sql, batch_rows)
                grand_inserted += len(batch_rows)
                batch_rows.clear()

            print(f"    done {pdf.name} in {time.perf_counter() - t_pdf:.1f}s")

        total_rows = conn.execute("SELECT COUNT(*) FROM mq_docs_chunks;").fetchone()[0]
        print(
            f"\nFinished in {time.perf_counter() - t_all:.1f}s! "
            f"Inserted/updated {grand_inserted:,} chunks ({total_rows:,} total rows in mq_docs_chunks)."
        )


if __name__ == "__main__":
    main()
