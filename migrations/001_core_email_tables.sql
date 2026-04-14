-- ============================================================================
-- Migration 001: Core Email Tables
-- Email Ingestion Data Warehouse
--
-- This migration creates the primary email storage table with all metadata
-- fields needed for email processing, deduplication, and RAG search.
--
-- Prerequisites:
--   - PostgreSQL 14+ (for better JSON support)
--   - pgvector extension (installed in migration 002)
-- ============================================================================

BEGIN;

-- Enable required extensions
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- ============================================================================
-- Table: classified_emails
-- Primary storage for all ingested emails
-- ============================================================================

CREATE TABLE IF NOT EXISTS classified_emails (
    -- Primary key
    id SERIAL PRIMARY KEY,

    -- Gmail-specific identifiers
    gmail_id VARCHAR(255) UNIQUE NOT NULL,
    thread_id VARCHAR(255),

    -- Email metadata
    subject TEXT,
    sender_email VARCHAR(255),
    sender_name TEXT,
    sender_fingerprint VARCHAR(32),  -- MD5 hash of normalized sender email

    -- Recipients (PostgreSQL arrays)
    recipient_emails TEXT[],
    cc_emails TEXT[],
    bcc_emails TEXT[],

    -- Timestamps
    date_sent TIMESTAMP WITH TIME ZONE,
    date_received TIMESTAMP WITH TIME ZONE DEFAULT NOW(),

    -- Email content
    body_text TEXT,
    body_html TEXT,
    snippet TEXT,  -- Gmail snippet preview

    -- Gmail labels
    labels TEXT[],

    -- Attachment tracking
    has_attachments BOOLEAN DEFAULT FALSE,
    attachment_count INTEGER DEFAULT 0,

    -- Email size (from Gmail API)
    raw_size INTEGER,

    -- Email threading headers (RFC 5322)
    message_id TEXT,
    in_reply_to TEXT,
    "references" TEXT[],  -- Quoted because REFERENCES is a reserved word

    -- Deduplication fields
    content_fingerprint VARCHAR(64),  -- SHA-256 of normalized content
    duplicate_group_id INTEGER,  -- FK to email_duplicate_groups (added later)
    normalization_version INTEGER DEFAULT 2,  -- Track normalization algorithm version

    -- Pipeline processing flags
    pipeline_processed BOOLEAN DEFAULT FALSE,
    embeddings_created BOOLEAN DEFAULT FALSE,
    chunks_created BOOLEAN DEFAULT FALSE,
    enhanced_embedding_created BOOLEAN DEFAULT FALSE,
    human_verified BOOLEAN DEFAULT FALSE,
    urls_extracted_at TIMESTAMP WITH TIME ZONE,

    -- Importance scoring (computed)
    importance_score FLOAT,

    -- Audit timestamps
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- ============================================================================
-- Indexes for classified_emails
-- Designed for common query patterns in the email pipeline
-- ============================================================================

-- Primary lookups
CREATE INDEX IF NOT EXISTS idx_classified_emails_gmail_id
    ON classified_emails(gmail_id);
CREATE INDEX IF NOT EXISTS idx_classified_emails_thread
    ON classified_emails(thread_id);

-- Date-based queries (most common for incremental processing)
CREATE INDEX IF NOT EXISTS idx_classified_emails_date
    ON classified_emails(date_sent DESC);
CREATE INDEX IF NOT EXISTS idx_classified_emails_received
    ON classified_emails(date_received DESC);

-- Sender queries (for sender profile building)
CREATE INDEX IF NOT EXISTS idx_classified_emails_sender
    ON classified_emails(sender_email);
CREATE INDEX IF NOT EXISTS idx_classified_emails_sender_fingerprint
    ON classified_emails(sender_fingerprint);

-- Pipeline processing (for batch operations)
CREATE INDEX IF NOT EXISTS idx_classified_emails_processed
    ON classified_emails(pipeline_processed);
CREATE INDEX IF NOT EXISTS idx_classified_emails_chunks_created
    ON classified_emails(chunks_created);
CREATE INDEX IF NOT EXISTS idx_classified_emails_embeddings
    ON classified_emails(embeddings_created);

-- Deduplication
CREATE INDEX IF NOT EXISTS idx_classified_emails_fingerprint
    ON classified_emails(content_fingerprint);
CREATE INDEX IF NOT EXISTS idx_classified_emails_duplicate_group
    ON classified_emails(duplicate_group_id);

-- Combined index for unprocessed emails (common query pattern)
CREATE INDEX IF NOT EXISTS idx_classified_emails_unprocessed
    ON classified_emails(date_received DESC)
    WHERE chunks_created = FALSE;

-- ============================================================================
-- Table: email_embeddings (legacy, kept for compatibility)
-- Original single-embedding-per-email approach
-- Most applications should use email_chunks instead
-- ============================================================================

CREATE TABLE IF NOT EXISTS email_embeddings (
    id SERIAL PRIMARY KEY,
    email_id INTEGER REFERENCES classified_emails(id) ON DELETE CASCADE,
    embedding_text TEXT,  -- The text that was embedded
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    UNIQUE(email_id)
);

-- Note: The actual embedding column is added in migration 002 after pgvector is enabled
-- ALTER TABLE email_embeddings ADD COLUMN embedding VECTOR(384);

CREATE INDEX IF NOT EXISTS idx_email_embeddings_email
    ON email_embeddings(email_id);

-- ============================================================================
-- Function: Update timestamp trigger
-- Automatically updates updated_at on row modification
-- ============================================================================

CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Apply trigger to classified_emails
DROP TRIGGER IF EXISTS update_classified_emails_timestamp ON classified_emails;
CREATE TRIGGER update_classified_emails_timestamp
    BEFORE UPDATE ON classified_emails
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();

-- ============================================================================
-- Comments for documentation
-- ============================================================================

COMMENT ON TABLE classified_emails IS
'Primary storage for all ingested emails. Each row represents one email message
extracted from Gmail via the service account API. This table is the foundation
for all downstream processing including chunking, embedding, and classification.';

COMMENT ON COLUMN classified_emails.gmail_id IS
'Unique Gmail message ID. Used for deduplication and API lookups.';

COMMENT ON COLUMN classified_emails.thread_id IS
'Gmail conversation thread ID. Groups related emails together.';

COMMENT ON COLUMN classified_emails.sender_fingerprint IS
'MD5 hash of the lowercased, normalized sender email. Used for efficient
sender profile lookups without storing PII in indexes.';

COMMENT ON COLUMN classified_emails.content_fingerprint IS
'SHA-256 hash of normalized email content. Used for deduplication across
forwards and replies. See email_normalization.py for normalization logic.';

COMMENT ON COLUMN classified_emails.duplicate_group_id IS
'Links to email_duplicate_groups for emails with identical content fingerprints.
NULL if this is a unique email.';

COMMENT ON COLUMN classified_emails.normalization_version IS
'Version of the normalization algorithm used to generate content_fingerprint.
Allows re-processing when algorithm changes.';

COMMIT;
