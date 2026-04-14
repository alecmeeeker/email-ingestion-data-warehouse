#!/usr/bin/env python3
"""
Email Participant Extraction System

Extracts participants (sender, recipients, CC, BCC) from classified_emails
and populates email_participants table with structured role-based records.

Features:
  - Parses "Name <email>" format headers
  - Generates MD5 fingerprints for cross-email linking
  - Tracks position (primary recipient, CC position)
  - Extracts domain for organizational analysis
  - Batch processing with transaction safety

Usage:
    python participant_extractor.py              # Process all missing
    python participant_extractor.py --incremental # Only new emails
    python participant_extractor.py --dry-run     # Preview changes
    python participant_extractor.py --limit 1000  # Limit processing

Environment Variables:
    DB_NAME: Database name (default: email_warehouse)
    DB_USER: Database user (default: postgres)
    DB_HOST: Database host (default: localhost)

Originally developed for Bushwick Daily's email ingestion pipeline.
"""

import argparse
import hashlib
import logging
import os
import re
import sys

import psycopg2
from psycopg2.extras import execute_batch
from tqdm import tqdm

# Database configuration from environment
DB_CONFIG = {
    "dbname": os.getenv("DB_NAME", "email_warehouse"),
    "user": os.getenv("DB_USER", "postgres"),
    "host": os.getenv("DB_HOST", "localhost"),
}

# Add password if provided
if os.getenv("DB_PASSWORD"):
    DB_CONFIG["password"] = os.getenv("DB_PASSWORD")
if os.getenv("DB_PORT"):
    DB_CONFIG["port"] = int(os.getenv("DB_PORT", "5432"))

# Configure logging
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s - %(levelname)s - %(message)s",
    handlers=[logging.FileHandler("participant_extraction.log"), logging.StreamHandler(sys.stdout)],
)
logger = logging.getLogger(__name__)


class ParticipantExtractor:
    """Main class for extracting email participants."""

    def __init__(self, dry_run=False):
        self.dry_run = dry_run
        self.conn = None
        self.stats = {"emails_processed": 0, "participants_created": 0, "errors": 0, "skipped": 0}

    def connect_database(self):
        """Establish database connection."""
        try:
            self.conn = psycopg2.connect(**DB_CONFIG)
            self.conn.autocommit = False
            logger.info("Database connection established")
        except Exception as e:
            logger.error(f"Failed to connect to database: {e}")
            raise

    def extract_email_and_name(self, email_string: str) -> tuple[str, str | None]:
        """
        Extract email and name from strings like:
        - "John Doe <john@example.com>"
        - "john@example.com"
        - "<john@example.com>"
        """
        if not email_string or not isinstance(email_string, str):
            return "", None

        email_string = email_string.strip()

        # Pattern for "Name <email>" format
        pattern = r"^([^<>]+?)\s*<([^<>]+@[^<>]+)>$"
        match = re.match(pattern, email_string)

        if match:
            name = match.group(1).strip().strip('"').strip("'")
            email = match.group(2).strip().lower()
            return email, name if name else None

        # Just email address
        email_pattern = r"^<?([^<>]+@[^<>]+)>?$"
        match = re.match(email_pattern, email_string)

        if match:
            return match.group(1).strip().lower(), None

        # Fallback - try to extract email from string
        email_match = re.search(r"([a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})", email_string)
        if email_match:
            return email_match.group(1).lower(), None

        return "", None

    def generate_participant_fingerprint(self, email: str) -> str:
        """Generate consistent MD5 participant fingerprint."""
        normalized_email = email.lower().strip()
        return hashlib.md5(normalized_email.encode("utf-8")).hexdigest()

    def extract_domain(self, email: str) -> str:
        """Extract domain from email address."""
        if "@" in email:
            return email.split("@")[1].lower()
        return ""

    def determine_primary_recipient(
        self, recipient_email: str, position: int, total_recipients: int
    ) -> bool:
        """Determine if this is the primary recipient (first in TO field)."""
        return position == 0

    def create_participant_record(
        self,
        email_record: dict,
        participant_email: str,
        participant_name: str | None,
        role: str,
        cc_position: int | None = None,
        is_primary_recipient: bool = False,
    ) -> dict | None:
        """Create a participant record dictionary."""

        if not participant_email:
            return None

        return {
            "email_id": email_record["id"],
            "participant_email": participant_email,
            "participant_name": participant_name,
            "participant_fingerprint": self.generate_participant_fingerprint(participant_email),
            "role": role,
            "participant_domain": self.extract_domain(participant_email),
            "email_date": email_record["date_sent"],
            "email_subject_snippet": (
                email_record["subject"][:100] if email_record["subject"] else None
            ),
            "is_primary_recipient": is_primary_recipient,
            "cc_position": cc_position,
            "sender_organization": None,
            "sender_classification": None,
            "email_pipeline_types": email_record.get("pipeline_types", []),
        }

    def extract_participants_from_email(self, email_record: dict) -> list[dict]:
        """Extract all participants from a single email record."""
        participants = []

        try:
            # 1. Extract sender
            if email_record["sender_email"]:
                sender_email, sender_name = self.extract_email_and_name(email_record["sender_email"])
                if sender_email:
                    sender_record = self.create_participant_record(
                        email_record=email_record,
                        participant_email=sender_email,
                        participant_name=sender_name or email_record.get("sender_name"),
                        role="sender",
                    )
                    if sender_record:
                        participants.append(sender_record)

            # 2. Extract recipients
            recipient_emails = email_record.get("recipient_emails", []) or []
            if isinstance(recipient_emails, list):
                for i, recipient_string in enumerate(recipient_emails):
                    if recipient_string:
                        recipient_email, recipient_name = self.extract_email_and_name(recipient_string)
                        if recipient_email:
                            recipient_record = self.create_participant_record(
                                email_record=email_record,
                                participant_email=recipient_email,
                                participant_name=recipient_name,
                                role="recipient",
                                is_primary_recipient=self.determine_primary_recipient(
                                    recipient_email, i, len(recipient_emails)
                                ),
                            )
                            if recipient_record:
                                participants.append(recipient_record)

            # 3. Extract CC participants with position tracking
            cc_emails = email_record.get("cc_emails", []) or []
            if isinstance(cc_emails, list):
                for i, cc_string in enumerate(cc_emails):
                    if cc_string:
                        cc_email, cc_name = self.extract_email_and_name(cc_string)
                        if cc_email:
                            cc_record = self.create_participant_record(
                                email_record=email_record,
                                participant_email=cc_email,
                                participant_name=cc_name,
                                role="cc",
                                cc_position=i + 1,
                            )
                            if cc_record:
                                participants.append(cc_record)

            # 4. Extract BCC participants
            bcc_emails = email_record.get("bcc_emails", []) or []
            if isinstance(bcc_emails, list):
                for bcc_string in bcc_emails:
                    if bcc_string:
                        bcc_email, bcc_name = self.extract_email_and_name(bcc_string)
                        if bcc_email:
                            bcc_record = self.create_participant_record(
                                email_record=email_record,
                                participant_email=bcc_email,
                                participant_name=bcc_name,
                                role="bcc",
                            )
                            if bcc_record:
                                participants.append(bcc_record)

            return participants

        except Exception as e:
            logger.error(f"Error extracting participants from email {email_record.get('id', 'unknown')}: {e}")
            self.stats["errors"] += 1
            return []

    def get_emails_needing_participants(self, limit: int | None = None) -> list[dict]:
        """Get emails that need participant extraction."""
        cursor = self.conn.cursor()

        query = """
            SELECT
                ce.id,
                ce.subject,
                ce.sender_email,
                ce.sender_name,
                ce.recipient_emails,
                ce.cc_emails,
                ce.bcc_emails,
                ce.date_sent,
                ce.created_at
            FROM classified_emails ce
            LEFT JOIN email_participants ep ON ce.id = ep.email_id
            WHERE ep.email_id IS NULL
            ORDER BY ce.created_at DESC
        """

        if limit:
            query += f" LIMIT {limit}"

        cursor.execute(query)
        columns = [desc[0] for desc in cursor.description]
        emails = [dict(zip(columns, row, strict=False)) for row in cursor.fetchall()]

        logger.info(f"Found {len(emails)} emails needing participant extraction")
        return emails

    def insert_participants_batch(self, participants: list[dict]) -> bool:
        """Insert participant records in batch."""
        if not participants:
            return True

        if self.dry_run:
            logger.info(f"DRY RUN: Would insert {len(participants)} participant records")
            return True

        cursor = self.conn.cursor()

        try:
            insert_query = """
                INSERT INTO email_participants (
                    email_id, participant_email, participant_name, participant_fingerprint,
                    role, participant_domain, email_date, email_subject_snippet,
                    is_primary_recipient, cc_position, sender_organization,
                    sender_classification, email_pipeline_types, created_at
                ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, NOW())
                ON CONFLICT (email_id, participant_email, role) DO NOTHING
            """

            batch_data = []
            for p in participants:
                batch_data.append(
                    (
                        p["email_id"],
                        p["participant_email"],
                        p["participant_name"],
                        p["participant_fingerprint"],
                        p["role"],
                        p["participant_domain"],
                        p["email_date"],
                        p["email_subject_snippet"],
                        p["is_primary_recipient"],
                        p["cc_position"],
                        p["sender_organization"],
                        p["sender_classification"],
                        p["email_pipeline_types"],
                    )
                )

            execute_batch(cursor, insert_query, batch_data, page_size=1000)
            self.conn.commit()

            self.stats["participants_created"] += len(participants)
            return True

        except Exception as e:
            logger.error(f"Error inserting participant batch: {e}")
            self.conn.rollback()
            self.stats["errors"] += 1
            return False

    def process_emails_batch(self, emails: list[dict], batch_size: int = 500) -> bool:
        """Process emails in batches."""
        total_emails = len(emails)

        for i in tqdm(range(0, total_emails, batch_size), desc="Processing email batches"):
            batch = emails[i : i + batch_size]

            all_participants = []

            for email_record in batch:
                try:
                    participants = self.extract_participants_from_email(email_record)
                    all_participants.extend(participants)
                    self.stats["emails_processed"] += 1

                except Exception as e:
                    logger.error(f"Error processing email {email_record['id']}: {e}")
                    self.stats["errors"] += 1
                    continue

            if all_participants:
                success = self.insert_participants_batch(all_participants)
                if not success:
                    logger.error(f"Failed to insert participants for batch starting at email {i}")

            if (i // batch_size) % 10 == 0:
                logger.info(
                    f"Processed {min(i + batch_size, total_emails)}/{total_emails} emails. "
                    f"Created {self.stats['participants_created']} participants. "
                    f"Errors: {self.stats['errors']}"
                )

        return True

    def validate_extraction_readiness(self) -> bool:
        """Validate system is ready for extraction."""
        logger.info("Validating extraction readiness...")

        try:
            cursor = self.conn.cursor()

            cursor.execute("SELECT COUNT(*) FROM email_participants LIMIT 1")
            logger.info("email_participants table accessible")

            cursor.execute("SELECT COUNT(*) FROM classified_emails LIMIT 1")
            logger.info("classified_emails table accessible")

            test_fingerprint = self.generate_participant_fingerprint("test@example.com")
            assert len(test_fingerprint) == 32
            logger.info("Participant fingerprint generation working")

            email, name = self.extract_email_and_name("John Doe <john@example.com>")
            assert email == "john@example.com"
            assert name == "John Doe"
            logger.info("Email parsing logic working")

            return True

        except Exception as e:
            logger.error(f"Validation failed: {e}")
            return False

    def run_extraction(self, incremental: bool = True, limit: int | None = None) -> bool:
        """Run the complete extraction process."""
        logger.info("Starting email participant extraction...")
        logger.info(f"Mode: {'Incremental' if incremental else 'Full'}")
        logger.info(f"Dry run: {self.dry_run}")

        try:
            self.connect_database()

            if not self.validate_extraction_readiness():
                logger.error("Pre-extraction validation failed")
                return False

            emails = self.get_emails_needing_participants(limit=limit)

            if not emails:
                logger.info("No emails need participant extraction")
                return True

            success = self.process_emails_batch(emails)

            logger.info("Extraction completed!")
            logger.info("Statistics:")
            logger.info(f"  Emails processed: {self.stats['emails_processed']:,}")
            logger.info(f"  Participants created: {self.stats['participants_created']:,}")
            logger.info(f"  Errors: {self.stats['errors']:,}")

            if self.stats["emails_processed"] > 0:
                success_rate = (self.stats["emails_processed"] - self.stats["errors"]) / self.stats["emails_processed"]
                logger.info(f"  Success rate: {success_rate * 100:.1f}%")

            return success

        except Exception as e:
            logger.error(f"Extraction failed: {e}")
            return False

        finally:
            if self.conn:
                self.conn.close()


def main():
    """Main function with argument parsing."""
    parser = argparse.ArgumentParser(description="Extract email participants from classified_emails")
    parser.add_argument("--dry-run", action="store_true", help="Run in dry-run mode (no database changes)")
    parser.add_argument("--incremental", action="store_true", default=True, help="Only process emails missing participants")
    parser.add_argument("--full", action="store_true", help="Process all emails")
    parser.add_argument("--limit", type=int, default=None, help="Limit number of emails to process")

    args = parser.parse_args()

    incremental = not args.full

    extractor = ParticipantExtractor(dry_run=args.dry_run)
    success = extractor.run_extraction(incremental=incremental, limit=args.limit)

    if success:
        logger.info("Extraction completed successfully!")
        sys.exit(0)
    else:
        logger.error("Extraction failed!")
        sys.exit(1)


if __name__ == "__main__":
    main()
