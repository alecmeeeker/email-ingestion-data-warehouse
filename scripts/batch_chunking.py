#!/usr/bin/env python3
"""
Batch Email Chunking with Embeddings

This script processes emails from classified_emails and creates semantic chunks
with vector embeddings in the email_chunks table.

Design Philosophy:
  - Uses all-MiniLM-L6-v2 for CPU efficiency (no GPU required)
  - Word-based chunking for email content (not document-style)
  - Handles short emails specially (subject + snippet)
  - Batch processing with commits for resumability
  - Supports offline mode with cached models

Usage:
    python batch_chunking.py

Environment Variables:
    DB_NAME: Database name (default: email_warehouse)
    DB_USER: Database user (default: postgres)
    DB_HOST: Database host (default: localhost)
    HF_HUB_OFFLINE: Set to 1 for cached models only
    EMBEDDING_MODEL: Model name (default: sentence-transformers/all-MiniLM-L6-v2)
    BATCH_SIZE: Emails per batch (default: 200)

Originally developed for Bushwick Daily's email ingestion pipeline.
"""

import os
import re
import time
import traceback
from datetime import datetime

import psycopg2
import psycopg2.extras
from sentence_transformers import SentenceTransformer

# Configuration from environment
DB_NAME = os.getenv("DB_NAME", "email_warehouse")
DB_USER = os.getenv("DB_USER", "postgres")
DB_HOST = os.getenv("DB_HOST", "localhost")
DB_PASSWORD = os.getenv("DB_PASSWORD", "")
DB_PORT = int(os.getenv("DB_PORT", "5432"))

BATCH_SIZE = int(os.getenv("BATCH_SIZE", "200"))
EMBEDDING_MODEL = os.getenv("EMBEDDING_MODEL", "sentence-transformers/all-MiniLM-L6-v2")


class CompleteProcessor:
    """Process emails into chunks with embeddings."""

    def __init__(self):
        print(f"[{datetime.now().strftime('%H:%M:%S')}] Initializing complete processor...")

        # Load embedding model (handles offline mode)
        self.model = self._load_model()

        # Database connection
        self.conn = self._connect_database()
        self.conn.autocommit = False
        print("Database connected successfully")

    def _load_model(self) -> SentenceTransformer:
        """Load the embedding model, supporting offline mode."""
        # Check if we're in offline mode
        if os.environ.get("HF_HUB_OFFLINE") == "1":
            # Try common cache locations
            cache_paths = [
                os.path.expanduser(
                    "~/.cache/huggingface/hub/models--sentence-transformers--all-MiniLM-L6-v2/snapshots"
                ),
                os.path.expanduser("~/.cache/torch/sentence_transformers"),
            ]

            for cache_path in cache_paths:
                if os.path.exists(cache_path):
                    # Find the latest snapshot
                    try:
                        snapshots = os.listdir(cache_path)
                        if snapshots:
                            snapshot_path = os.path.join(cache_path, snapshots[0])
                            return SentenceTransformer(snapshot_path, device="cpu")
                    except Exception:
                        continue

            # Fallback to local_files_only mode
            return SentenceTransformer(EMBEDDING_MODEL, device="cpu", local_files_only=True)
        else:
            return SentenceTransformer(EMBEDDING_MODEL, device="cpu")

    def _connect_database(self):
        """Establish database connection."""
        conn_params = {
            "dbname": DB_NAME,
            "user": DB_USER,
            "host": DB_HOST,
        }
        if DB_PASSWORD:
            conn_params["password"] = DB_PASSWORD
        if DB_PORT:
            conn_params["port"] = DB_PORT

        return psycopg2.connect(**conn_params)

    def process_short_emails(self) -> int:
        """Process emails with body text < 50 chars."""
        with self.conn.cursor(cursor_factory=psycopg2.extras.DictCursor) as cur:
            cur.execute(
                """
                SELECT ce.id, ce.subject, ce.snippet, ce.sender_email, ce.body_text
                FROM classified_emails ce
                WHERE NOT EXISTS (SELECT 1 FROM email_chunks WHERE email_id = ce.id)
                AND LENGTH(COALESCE(ce.body_text, '')) < 50
                AND (ce.subject IS NOT NULL OR ce.snippet IS NOT NULL)
                ORDER BY ce.id DESC
                LIMIT %s
            """,
                (BATCH_SIZE * 2,),
            )  # Larger batch for short emails

            emails = cur.fetchall()
            if not emails:
                return 0

            texts = []
            for email in emails:
                text = f"Subject: {email.get('subject', 'No Subject')}\n"
                if email.get("snippet"):
                    text += f"Preview: {email['snippet'][:500]}"
                elif email.get("body_text") and len(email["body_text"].strip()) > 0:
                    text += f"Body: {email['body_text'].strip()}"
                texts.append(text)

            embeddings = self.model.encode(texts, batch_size=32, show_progress_bar=False)

            insert_data = []
            for email, embedding, text in zip(emails, embeddings, texts, strict=False):
                metadata = {
                    "email_id": email["id"],
                    "type": "short_email",
                    "subject": email.get("subject", ""),
                }
                insert_data.append(
                    (email["id"], 0, text[:500], embedding.tolist(), psycopg2.extras.Json(metadata))
                )

            psycopg2.extras.execute_values(
                cur,
                """
                INSERT INTO email_chunks
                (email_id, chunk_index, text, embedding, metadata)
                VALUES %s
                ON CONFLICT DO NOTHING
                """,
                insert_data,
                template="(%s, %s, %s, %s::vector, %s)",
            )

            self.conn.commit()
            return len(emails)

    def process_regular_emails(self) -> int:
        """Process all remaining emails."""
        with self.conn.cursor(cursor_factory=psycopg2.extras.DictCursor) as cur:
            cur.execute(
                """
                SELECT ce.id, ce.subject, ce.body_text, ce.body_html, ce.snippet
                FROM classified_emails ce
                WHERE NOT EXISTS (SELECT 1 FROM email_chunks WHERE email_id = ce.id)
                ORDER BY LENGTH(COALESCE(ce.body_text, '')) ASC
                LIMIT %s
            """,
                (BATCH_SIZE,),
            )

            emails = cur.fetchall()
            if not emails:
                return 0

            processed_count = 0
            for email in emails:
                try:
                    text = email.get("body_text", "")
                    if not text and email.get("body_html"):
                        text = re.sub("<[^<]+?>", "", email["body_html"])

                    # For very short emails, include subject and snippet
                    if len(text.strip()) < 50:
                        combined_text = f"Subject: {email.get('subject', 'No Subject')}\n"
                        if text.strip():
                            combined_text += f"Body: {text.strip()}\n"
                        if email.get("snippet"):
                            combined_text += f"Preview: {email.get('snippet', '')[:200]}"

                        embedding = self.model.encode([combined_text], show_progress_bar=False)[0]
                        cur.execute(
                            """
                            INSERT INTO email_chunks
                            (email_id, chunk_index, text, embedding, metadata)
                            VALUES (%s, %s, %s, %s::vector, %s)
                            ON CONFLICT DO NOTHING
                        """,
                            (
                                email["id"],
                                0,
                                combined_text[:500],
                                embedding.tolist(),
                                psycopg2.extras.Json({"type": "short_email"}),
                            ),
                        )
                        processed_count += 1
                        continue

                    # Truncate very long emails
                    if len(text) > 50000:
                        text = text[:50000] + "... [TRUNCATED]"

                    # Clean text
                    text = re.sub(r"https?://[^\s]+", " [URL] ", text)
                    text = re.sub(r"\s+", " ", text)

                    # Word-based chunking for longer emails
                    words = text.split()
                    chunks = []
                    current = []
                    size = 0

                    for word in words:
                        if size + len(word) + 1 > 500 and current:
                            chunk_text = " ".join(current)
                            if len(chunk_text) > 50:
                                chunks.append(chunk_text)
                            current = [word]
                            size = len(word)
                        else:
                            current.append(word)
                            size += len(word) + 1

                    if current:
                        chunk_text = " ".join(current)
                        if len(chunk_text) > 50:
                            chunks.append(chunk_text)

                    # Limit chunks per email
                    chunks = chunks[:30]

                    if chunks:
                        embeddings = self.model.encode(chunks, batch_size=32, show_progress_bar=False)

                        for i, (chunk, embedding) in enumerate(zip(chunks, embeddings, strict=False)):
                            metadata = {
                                "email_id": email["id"],
                                "chunk_index": i,
                                "total_chunks": len(chunks),
                            }
                            cur.execute(
                                """
                                INSERT INTO email_chunks
                                (email_id, chunk_index, text, embedding, metadata)
                                VALUES (%s, %s, %s, %s::vector, %s)
                                ON CONFLICT DO NOTHING
                            """,
                                (
                                    email["id"],
                                    i,
                                    chunk[:500],
                                    embedding.tolist(),
                                    psycopg2.extras.Json(metadata),
                                ),
                            )

                        processed_count += 1
                    else:
                        # No valid chunks - mark as processed anyway
                        cur.execute(
                            """
                            INSERT INTO email_chunks
                            (email_id, chunk_index, text, embedding, metadata)
                            VALUES (%s, 0, %s, %s::vector, %s)
                            ON CONFLICT DO NOTHING
                        """,
                            (
                                email["id"],
                                "SKIPPED: No valid chunks after processing",
                                [0.0] * 384,
                                psycopg2.extras.Json({"reason": "no_valid_chunks"}),
                            ),
                        )

                except Exception as e:
                    # Mark as processed with error
                    try:
                        cur.execute(
                            """
                            INSERT INTO email_chunks
                            (email_id, chunk_index, text, embedding, metadata)
                            VALUES (%s, 0, %s, %s::vector, %s)
                            ON CONFLICT DO NOTHING
                        """,
                            (
                                email["id"],
                                f"ERROR: {str(e)[:100]}",
                                [0.0] * 384,
                                psycopg2.extras.Json({"error": str(e)[:200]}),
                            ),
                        )
                    except Exception as inner_e:
                        print(f"WARNING: Failed to mark email {email['id']} as error: {inner_e}")
                        print(f"  Original error was: {str(e)[:200]}")
                        traceback.print_exc()

            self.conn.commit()
            return processed_count

    def run(self):
        """Process all emails."""
        start_time = time.time()
        total_short = 0
        total_regular = 0
        batch = 0

        while True:
            batch += 1

            # Process short emails
            short_count = self.process_short_emails()
            total_short += short_count

            # Process regular emails
            regular_count = self.process_regular_emails()
            total_regular += regular_count

            if short_count == 0 and regular_count == 0:
                break

            # Stats
            elapsed = time.time() - start_time
            rate = (total_short + total_regular) / (elapsed / 60) if elapsed > 0 else 0

            print(
                f"[Batch {batch}] Short: {short_count}, Regular: {regular_count} | "
                f"Total: {total_short + total_regular} | Rate: {rate:.0f}/min"
            )

            # Progress check
            with self.conn.cursor() as cur:
                cur.execute("SELECT COUNT(DISTINCT email_id) FROM email_chunks")
                chunked = cur.fetchone()[0]
                cur.execute("SELECT COUNT(*) FROM classified_emails")
                total = cur.fetchone()[0]
                if total > 0:
                    print(f"  Progress: {chunked:,}/{total:,} ({chunked / total * 100:.1f}%)")

        elapsed = time.time() - start_time
        print(f"\nCompleted in {elapsed / 60:.1f} minutes")
        print(f"Processed: {total_short} short + {total_regular} regular = {total_short + total_regular} total")

    def close(self):
        """Close database connection."""
        self.conn.close()


if __name__ == "__main__":
    processor = CompleteProcessor()
    try:
        processor.run()
    except KeyboardInterrupt:
        print("\nStopped by user")
    finally:
        processor.close()
