#!/usr/bin/env python3
"""
Batch LLM Email Classifier

This script classifies emails into 16 categories using Gemini (or other LLMs).
Includes deterministic pre-filtering to skip obvious cases and save API costs.

Classification Categories:
  - editorial_collaboration, freelance_pitch, story_lead_or_tip
  - opinion_or_letter_to_editor, press_release, strategic_partnership
  - legal_or_corporate, sales_or_advertising_inquiry, human_resources
  - financial_admin, community_event_listing, customer_service_or_feedback
  - public_or_legal_notice, internal_communication, general_inquiry
  - marketing_or_newsletter

Design Philosophy:
  - Deterministic rules bypass LLM for obvious cases (financial receipts, tech notifications)
  - Rule-based pre-filtering saves 30-50% of LLM API costs
  - Batch processing for efficiency
  - Confidence scores for downstream filtering

Usage:
    python batch_classifier.py --all --batch-size 50

Environment Variables:
    GEMINI_API_KEY: Google Gemini API key (required)
    DB_NAME: Database name (default: email_warehouse)
    DB_USER: Database user (default: postgres)
    DB_HOST: Database host (default: localhost)

Originally developed for Bushwick Daily's AI-powered newsroom.
"""

import json
import os
import sys
import time
from typing import Any

import psycopg2
import psycopg2.extras
import requests

# =============================================================================
# Configuration from Environment
# =============================================================================

DB_NAME = os.getenv("DB_NAME", "email_warehouse")
DB_USER = os.getenv("DB_USER", "postgres")
DB_HOST = os.getenv("DB_HOST", "localhost")
DB_PASSWORD = os.getenv("DB_PASSWORD", "")
DB_PORT = int(os.getenv("DB_PORT", "5432"))

# LLM Configuration - API key from environment
LLM_API_KEY = os.getenv("GEMINI_API_KEY")
if not LLM_API_KEY:
    print("ERROR: GEMINI_API_KEY environment variable is required")
    print("Get your API key from: https://makersuite.google.com/app/apikey")
    sys.exit(1)

LLM_API_URL = f"https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash-lite:generateContent?key={LLM_API_KEY}"

# =============================================================================
# Classification Labels
# =============================================================================

CLASSIFICATION_LABELS = [
    "editorial_collaboration",
    "freelance_pitch",
    "story_lead_or_tip",
    "opinion_or_letter_to_editor",
    "press_release",
    "strategic_partnership",
    "legal_or_corporate",
    "sales_or_advertising_inquiry",
    "human_resources",
    "financial_admin",
    "community_event_listing",
    "customer_service_or_feedback",
    "public_or_legal_notice",
    "internal_communication",
    "general_inquiry",
    "marketing_or_newsletter",
]


class BatchEmailClassifier:
    """Batch email classifier with deterministic pre-filtering."""

    # ==========================================================================
    # Deterministic Rule Sets
    # These senders are auto-classified without LLM calls (saves tokens)
    # ==========================================================================

    # Financial services - auto-classify as financial_admin
    FINANCIAL_SENDERS = [
        # Banks
        "noreply@td.com",
        "email@e.tdbank.com",
        "no-reply@chase.com",
        "alerts@bankofamerica.com",
        # Payment services
        "@venmo.com",
        "@zelle.com",
        "@cashapp.com",
        # Food delivery (receipts)
        "@ubereats.com",
        "@doordash.com",
        "@grubhub.com",
        "@seamless.com",
        # Transportation
        "@uber.com",
        "@lyftmail.com",
    ]

    # Tech services - auto-classify as general_inquiry
    TECH_SERVICES = [
        "@github.com",
        "notifications@github.com",
        "@patreon.com",
        "@discord.com",
        "@slack.com",
        "@trello.com",
        "@asana.com",
    ]

    # Newswire domains - auto-classify as press_release
    NEWSWIRE_DOMAINS = [
        "globenewswire.com",
        "prnewswire.com",
        "businesswire.com",
        "einpresswire.com",
        "prweb.com",
        "cision.com",
    ]

    # Marketing domains - auto-classify as marketing_or_newsletter
    MARKETING_DOMAINS = [
        "mailchimp.com",
        "constantcontact.com",
        "campaign-archive.com",
        "sendgrid.net",
        "klaviyo.com",
        "substack.com",
        "buttondown.email",
    ]

    def __init__(self):
        self.conn = self._connect_database()
        self.stats = {
            "total_processed": 0,
            "deterministic": 0,
            "llm_classified": 0,
            "errors": 0,
        }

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

    def apply_deterministic_rules(self, email: dict) -> str | None:
        """
        Apply deterministic rules to bypass LLM classification.
        Returns classification if rules match, None otherwise.
        """
        sender = email.get("sender_email", "").lower()

        # Check financial senders
        for pattern in self.FINANCIAL_SENDERS:
            if pattern in sender:
                return "financial_admin"

        # Check tech services
        for pattern in self.TECH_SERVICES:
            if pattern in sender:
                return "general_inquiry"

        # Check newswire domains
        for domain in self.NEWSWIRE_DOMAINS:
            if domain in sender:
                return "press_release"

        # Check marketing domains
        for domain in self.MARKETING_DOMAINS:
            if domain in sender:
                return "marketing_or_newsletter"

        return None

    def classify_with_llm(self, email: dict) -> tuple[str, float]:
        """
        Classify email using Gemini LLM.
        Returns (classification, confidence).
        """
        prompt = self._build_classification_prompt(email)

        try:
            response = requests.post(
                LLM_API_URL,
                json={
                    "contents": [{"parts": [{"text": prompt}]}],
                    "generationConfig": {
                        "temperature": 0.1,
                        "maxOutputTokens": 256,
                    },
                },
                headers={"Content-Type": "application/json"},
                timeout=30,
            )

            if response.status_code != 200:
                print(f"LLM API error: {response.status_code}")
                return "general_inquiry", 0.5

            result = response.json()
            text = result["candidates"][0]["content"]["parts"][0]["text"]

            # Parse JSON response
            try:
                parsed = json.loads(text.strip().replace("```json", "").replace("```", ""))
                classification = parsed.get("classification", "general_inquiry")
                confidence = parsed.get("confidence", 0.7)

                if classification not in CLASSIFICATION_LABELS:
                    classification = "general_inquiry"

                return classification, confidence

            except json.JSONDecodeError:
                # Fallback: look for classification in text
                for label in CLASSIFICATION_LABELS:
                    if label in text.lower():
                        return label, 0.6
                return "general_inquiry", 0.5

        except Exception as e:
            print(f"LLM classification error: {e}")
            return "general_inquiry", 0.5

    def _build_classification_prompt(self, email: dict) -> str:
        """Build the classification prompt."""
        subject = email.get("subject", "")[:200]
        sender = email.get("sender_email", "")
        body = email.get("body_text", "")[:1000]

        return f"""Classify this email into ONE category. Respond with JSON only.

Categories:
- editorial_collaboration: Collaboration requests for editorial content
- freelance_pitch: Story pitches from freelancers
- story_lead_or_tip: News tips from sources
- opinion_or_letter_to_editor: Op-eds, letters to editor
- press_release: Official press releases
- strategic_partnership: Business partnership proposals
- legal_or_corporate: Legal notices, corporate communications
- sales_or_advertising_inquiry: Sales pitches, ad inquiries
- human_resources: HR matters, job applications
- financial_admin: Financial records, receipts, invoices
- community_event_listing: Event announcements
- customer_service_or_feedback: Reader feedback, complaints
- public_or_legal_notice: Public notices
- internal_communication: Internal team emails
- general_inquiry: General questions
- marketing_or_newsletter: Marketing emails, newsletters

Email:
From: {sender}
Subject: {subject}
Body: {body}

Respond with JSON: {{"classification": "category_name", "confidence": 0.0-1.0}}"""

    def process_email(self, email: dict) -> dict:
        """Process a single email, returning classification result."""
        # Try deterministic rules first
        deterministic_result = self.apply_deterministic_rules(email)

        if deterministic_result:
            self.stats["deterministic"] += 1
            return {
                "email_id": email["id"],
                "classification": deterministic_result,
                "confidence": 1.0,
                "method": "deterministic",
            }

        # Fall back to LLM
        classification, confidence = self.classify_with_llm(email)
        self.stats["llm_classified"] += 1

        return {
            "email_id": email["id"],
            "classification": classification,
            "confidence": confidence,
            "method": "llm",
        }

    def save_classification(self, result: dict):
        """Save classification result to database."""
        with self.conn.cursor() as cur:
            cur.execute(
                """
                INSERT INTO email_classifications
                (email_id, classification_type, confidence_score, classification_method)
                VALUES (%s, %s, %s, %s)
                ON CONFLICT (email_id, classification_type)
                DO UPDATE SET confidence_score = EXCLUDED.confidence_score,
                              classification_method = EXCLUDED.classification_method
            """,
                (
                    result["email_id"],
                    result["classification"],
                    result["confidence"],
                    result["method"],
                ),
            )
        self.conn.commit()

    def get_unclassified_emails(self, limit: int = 100) -> list[dict]:
        """Get emails that haven't been classified yet."""
        with self.conn.cursor(cursor_factory=psycopg2.extras.DictCursor) as cur:
            cur.execute(
                """
                SELECT ce.id, ce.subject, ce.sender_email, ce.body_text
                FROM classified_emails ce
                LEFT JOIN email_classifications ec ON ce.id = ec.email_id
                WHERE ec.email_id IS NULL
                ORDER BY ce.date_received DESC
                LIMIT %s
            """,
                (limit,),
            )
            return [dict(row) for row in cur.fetchall()]

    def run(self, batch_size: int = 50, all_emails: bool = False):
        """Run the classification process."""
        print("Starting batch email classification...")
        print(f"Batch size: {batch_size}")

        total_processed = 0

        while True:
            emails = self.get_unclassified_emails(limit=batch_size)

            if not emails:
                print("No more emails to classify")
                break

            for email in emails:
                try:
                    result = self.process_email(email)
                    self.save_classification(result)
                    total_processed += 1

                    if total_processed % 10 == 0:
                        print(
                            f"Processed {total_processed} | "
                            f"Deterministic: {self.stats['deterministic']} | "
                            f"LLM: {self.stats['llm_classified']}"
                        )

                except Exception as e:
                    print(f"Error processing email {email['id']}: {e}")
                    self.stats["errors"] += 1

            if not all_emails:
                break

            # Rate limiting
            time.sleep(0.5)

        print("\n=== Classification Complete ===")
        print(f"Total processed: {total_processed}")
        print(f"Deterministic: {self.stats['deterministic']}")
        print(f"LLM classified: {self.stats['llm_classified']}")
        print(f"Errors: {self.stats['errors']}")

    def close(self):
        """Close database connection."""
        self.conn.close()


def main():
    import argparse

    parser = argparse.ArgumentParser(description="Batch classify emails using LLM")
    parser.add_argument("--batch-size", type=int, default=50, help="Batch size")
    parser.add_argument("--all", action="store_true", help="Process all unclassified emails")
    args = parser.parse_args()

    classifier = BatchEmailClassifier()
    try:
        classifier.run(batch_size=args.batch_size, all_emails=args.all)
    finally:
        classifier.close()


if __name__ == "__main__":
    main()
