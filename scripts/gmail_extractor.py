#!/usr/bin/env python3
"""
Gmail Service Account Extractor with Deduplication

This script extracts emails from Gmail using a service account with domain-wide
delegation, applying fingerprinting for deduplication.

Features:
  - Service account authentication with delegation
  - Complete email metadata extraction (headers, body, attachments)
  - Content fingerprinting for deduplication
  - Incremental extraction (only new emails)
  - Batch processing with progress tracking

Setup Requirements:
  1. Create a Google Cloud project
  2. Enable Gmail API
  3. Create a service account
  4. Enable domain-wide delegation
  5. Grant Gmail API scopes in Google Workspace admin

Usage:
    python gmail_extractor.py                    # Extract new emails
    python gmail_extractor.py --start-date 2024/01/01
    python gmail_extractor.py --max-results 100

Environment Variables:
    GOOGLE_SERVICE_ACCOUNT_FILE: Path to service account JSON file
    GMAIL_DELEGATE_EMAIL: Email address to impersonate
    DB_NAME, DB_USER, DB_HOST: Database connection

Originally developed for Bushwick Daily's email ingestion pipeline.
"""

import base64
import os
import sys
from datetime import datetime, timezone
from email.utils import parseaddr, parsedate_to_datetime

import psycopg2
from google.oauth2 import service_account
from googleapiclient.discovery import build
from tqdm import tqdm

# Local imports
from scripts.email_deduplication import generate_complete_fingerprints
from scripts.email_normalization import EmailNormalizer

# =============================================================================
# Configuration from Environment
# =============================================================================

SERVICE_ACCOUNT_FILE = os.getenv("GOOGLE_SERVICE_ACCOUNT_FILE")
DELEGATE_EMAIL = os.getenv("GMAIL_DELEGATE_EMAIL")

if not SERVICE_ACCOUNT_FILE:
    print("ERROR: GOOGLE_SERVICE_ACCOUNT_FILE environment variable is required")
    print("Set the path to your Google Cloud service account JSON file")
    sys.exit(1)

if not DELEGATE_EMAIL:
    print("ERROR: GMAIL_DELEGATE_EMAIL environment variable is required")
    print("Set the email address you want to impersonate")
    sys.exit(1)

# Gmail API scopes
SCOPES = [
    "https://www.googleapis.com/auth/gmail.readonly",
    "https://www.googleapis.com/auth/gmail.modify",
]

# Database configuration
DB_NAME = os.getenv("DB_NAME", "email_warehouse")
DB_USER = os.getenv("DB_USER", "postgres")
DB_HOST = os.getenv("DB_HOST", "localhost")
DB_PASSWORD = os.getenv("DB_PASSWORD", "")
DB_PORT = int(os.getenv("DB_PORT", "5432"))


class GmailServiceAccountExtractor:
    """Extract Gmail data using service account with delegation and deduplication."""

    def __init__(self):
        self.service = self.authenticate_service_account()
        self.db_conn = self._connect_database()
        self.normalizer = EmailNormalizer()
        self.setup_database()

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

    def authenticate_service_account(self):
        """Authenticate using service account with delegation."""
        try:
            credentials = service_account.Credentials.from_service_account_file(
                SERVICE_ACCOUNT_FILE, scopes=SCOPES
            )

            # Create delegated credentials
            delegated_credentials = credentials.with_subject(DELEGATE_EMAIL)

            # Build Gmail service
            service = build("gmail", "v1", credentials=delegated_credentials)

            print(f"Authenticated as {DELEGATE_EMAIL} using service account")
            return service

        except Exception as e:
            print(f"Authentication failed: {e}")
            print("Make sure service account file exists and has proper permissions")
            raise

    def setup_database(self):
        """Ensure database tables exist."""
        cursor = self.db_conn.cursor()

        # Check if classified_emails table exists
        cursor.execute("""
            SELECT EXISTS (
                SELECT FROM information_schema.tables
                WHERE table_name = 'classified_emails'
            )
        """)

        if not cursor.fetchone()[0]:
            print("WARNING: classified_emails table does not exist")
            print("Run migrations first: psql -d email_warehouse -f migrations/001_core_email_tables.sql")
            sys.exit(1)

        self.db_conn.commit()

    def get_latest_email_date(self) -> str:
        """Get the date of the most recent email for incremental extraction."""
        cursor = self.db_conn.cursor()
        cursor.execute("SELECT MAX(date_received) FROM classified_emails")
        result = cursor.fetchone()[0]

        if result:
            return result.strftime("%Y/%m/%d")
        return None

    def extract_emails(
        self,
        start_date: str | None = None,
        max_results: int = 500,
        query: str = "",
    ) -> list[str]:
        """
        Extract email IDs from Gmail.

        Args:
            start_date: Start date in YYYY/MM/DD format
            max_results: Maximum number of emails to extract
            query: Additional Gmail search query

        Returns:
            List of Gmail message IDs
        """
        # Build search query
        search_query = query
        if start_date:
            search_query += f" after:{start_date}"

        print(f"Searching emails with query: {search_query or '(all emails)'}")

        message_ids = []
        page_token = None

        while len(message_ids) < max_results:
            try:
                results = (
                    self.service.users()
                    .messages()
                    .list(
                        userId="me",
                        q=search_query,
                        maxResults=min(100, max_results - len(message_ids)),
                        pageToken=page_token,
                    )
                    .execute()
                )

                messages = results.get("messages", [])
                message_ids.extend([m["id"] for m in messages])

                page_token = results.get("nextPageToken")
                if not page_token:
                    break

            except Exception as e:
                print(f"Error listing messages: {e}")
                break

        print(f"Found {len(message_ids)} emails")
        return message_ids[:max_results]

    def get_existing_gmail_ids(self) -> set:
        """Get set of Gmail IDs already in database."""
        cursor = self.db_conn.cursor()
        cursor.execute("SELECT gmail_id FROM classified_emails")
        return {row[0] for row in cursor.fetchall()}

    def extract_message_data(self, message_id: str) -> dict | None:
        """Extract full message data from Gmail API."""
        try:
            message = (
                self.service.users()
                .messages()
                .get(userId="me", id=message_id, format="full")
                .execute()
            )

            headers = {h["name"].lower(): h["value"] for h in message["payload"].get("headers", [])}

            # Parse sender
            sender_raw = headers.get("from", "")
            sender_name, sender_email = parseaddr(sender_raw)

            # Parse recipients
            to_raw = headers.get("to", "")
            recipient_emails = [parseaddr(r)[1] for r in to_raw.split(",") if parseaddr(r)[1]]

            cc_raw = headers.get("cc", "")
            cc_emails = [parseaddr(r)[1] for r in cc_raw.split(",") if parseaddr(r)[1]] if cc_raw else []

            bcc_raw = headers.get("bcc", "")
            bcc_emails = [parseaddr(r)[1] for r in bcc_raw.split(",") if parseaddr(r)[1]] if bcc_raw else []

            # Parse date
            date_str = headers.get("date", "")
            try:
                date_sent = parsedate_to_datetime(date_str)
            except Exception:
                date_sent = datetime.now(timezone.utc)

            # Extract body
            body_text = ""
            body_html = ""

            def extract_body(payload):
                nonlocal body_text, body_html

                mime_type = payload.get("mimeType", "")

                if "parts" in payload:
                    for part in payload["parts"]:
                        extract_body(part)
                elif "body" in payload and payload["body"].get("data"):
                    data = base64.urlsafe_b64decode(payload["body"]["data"]).decode("utf-8", errors="ignore")
                    if mime_type == "text/plain":
                        body_text = data
                    elif mime_type == "text/html":
                        body_html = data

            extract_body(message["payload"])

            # Check for attachments
            has_attachments = False
            attachment_count = 0

            def count_attachments(payload):
                nonlocal has_attachments, attachment_count
                if "parts" in payload:
                    for part in payload["parts"]:
                        if part.get("filename"):
                            has_attachments = True
                            attachment_count += 1
                        count_attachments(part)

            count_attachments(message["payload"])

            return {
                "gmail_id": message_id,
                "thread_id": message.get("threadId"),
                "subject": headers.get("subject", ""),
                "sender_email": sender_email,
                "sender_name": sender_name,
                "recipient_emails": recipient_emails,
                "cc_emails": cc_emails,
                "bcc_emails": bcc_emails,
                "date_sent": date_sent,
                "body_text": body_text,
                "body_html": body_html,
                "snippet": message.get("snippet", ""),
                "labels": message.get("labelIds", []),
                "has_attachments": has_attachments,
                "attachment_count": attachment_count,
                "raw_size": message.get("sizeEstimate", 0),
                "message_id": headers.get("message-id"),
                "in_reply_to": headers.get("in-reply-to"),
                "references": headers.get("references", "").split() if headers.get("references") else [],
            }

        except Exception as e:
            print(f"Error extracting message {message_id}: {e}")
            return None

    def save_email(self, email_data: dict) -> bool:
        """Save email to database with fingerprinting."""
        try:
            # Generate fingerprints
            fingerprints = generate_complete_fingerprints(email_data)

            cursor = self.db_conn.cursor()

            cursor.execute(
                """
                INSERT INTO classified_emails (
                    gmail_id, thread_id, subject, sender_email, sender_name,
                    recipient_emails, cc_emails, bcc_emails, date_sent, date_received,
                    body_text, body_html, snippet, labels, has_attachments,
                    attachment_count, raw_size, message_id, in_reply_to, "references",
                    content_fingerprint
                ) VALUES (
                    %s, %s, %s, %s, %s, %s, %s, %s, %s, NOW(),
                    %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s
                )
                ON CONFLICT (gmail_id) DO NOTHING
                RETURNING id
            """,
                (
                    email_data["gmail_id"],
                    email_data["thread_id"],
                    email_data["subject"],
                    email_data["sender_email"],
                    email_data["sender_name"],
                    email_data["recipient_emails"],
                    email_data["cc_emails"],
                    email_data["bcc_emails"],
                    email_data["date_sent"],
                    email_data["body_text"],
                    email_data["body_html"],
                    email_data["snippet"],
                    email_data["labels"],
                    email_data["has_attachments"],
                    email_data["attachment_count"],
                    email_data["raw_size"],
                    email_data["message_id"],
                    email_data["in_reply_to"],
                    email_data["references"],
                    fingerprints.full_content_hash,
                ),
            )

            result = cursor.fetchone()
            self.db_conn.commit()

            if result:
                # Save detailed fingerprints
                email_id = result[0]
                cursor.execute(
                    """
                    INSERT INTO email_fingerprints_v2 (
                        email_id, new_content_hash, quoted_content_hash, full_content_hash,
                        structure_hash, thread_hash, recipient_set_hash,
                        has_meaningful_new_content, new_content_intent, email_type,
                        parsing_confidence, fingerprint_version
                    ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                    ON CONFLICT (email_id) DO NOTHING
                """,
                    (
                        email_id,
                        fingerprints.new_content_hash,
                        fingerprints.quoted_content_hash,
                        fingerprints.full_content_hash,
                        fingerprints.structure_hash,
                        fingerprints.thread_hash,
                        fingerprints.recipient_set_hash,
                        fingerprints.has_meaningful_new_content,
                        fingerprints.new_content_intent,
                        fingerprints.email_type,
                        fingerprints.parsing_confidence,
                        fingerprints.fingerprint_version,
                    ),
                )
                self.db_conn.commit()
                return True

            return False

        except Exception as e:
            print(f"Error saving email: {e}")
            self.db_conn.rollback()
            return False

    def run(
        self,
        start_date: str | None = None,
        max_results: int = 500,
        incremental: bool = True,
    ):
        """Run the extraction process."""
        print("\n=== Gmail Extraction ===")
        print(f"Delegate email: {DELEGATE_EMAIL}")
        print(f"Max results: {max_results}")
        print(f"Incremental: {incremental}")

        # Get start date for incremental extraction
        if incremental and not start_date:
            start_date = self.get_latest_email_date()
            if start_date:
                print(f"Incremental start date: {start_date}")

        # Get existing IDs to skip
        existing_ids = self.get_existing_gmail_ids()
        print(f"Existing emails in database: {len(existing_ids)}")

        # Extract message IDs
        message_ids = self.extract_emails(start_date=start_date, max_results=max_results)

        # Filter out existing
        new_ids = [mid for mid in message_ids if mid not in existing_ids]
        print(f"New emails to process: {len(new_ids)}")

        if not new_ids:
            print("No new emails to extract")
            return

        # Process emails
        saved_count = 0
        skipped_count = 0

        for message_id in tqdm(new_ids, desc="Extracting emails"):
            email_data = self.extract_message_data(message_id)

            if email_data:
                if self.save_email(email_data):
                    saved_count += 1
                else:
                    skipped_count += 1
            else:
                skipped_count += 1

        print(f"\n=== Extraction Complete ===")
        print(f"Saved: {saved_count}")
        print(f"Skipped: {skipped_count}")

    def close(self):
        """Close database connection."""
        self.db_conn.close()


def main():
    import argparse

    parser = argparse.ArgumentParser(description="Extract emails from Gmail")
    parser.add_argument("--start-date", help="Start date (YYYY/MM/DD)")
    parser.add_argument("--max-results", type=int, default=500, help="Max emails to extract")
    parser.add_argument("--no-incremental", action="store_true", help="Disable incremental extraction")
    args = parser.parse_args()

    extractor = GmailServiceAccountExtractor()
    try:
        extractor.run(
            start_date=args.start_date,
            max_results=args.max_results,
            incremental=not args.no_incremental,
        )
    except KeyboardInterrupt:
        print("\nStopped by user")
    finally:
        extractor.close()


if __name__ == "__main__":
    main()
