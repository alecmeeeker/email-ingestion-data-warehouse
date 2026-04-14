-- ============================================================================
-- Migration 003: Email Deduplication Infrastructure
-- Email Ingestion Data Warehouse
--
-- This migration creates the deduplication infrastructure for detecting and
-- grouping duplicate emails. The system uses multiple hash strategies:
--
--   1. Content fingerprint (SHA-256): Full normalized content hash
--   2. Structure hash: Email structure/layout signature
--   3. New content hash: Fresh content only (excludes quoted text)
--   4. Quoted content hash: Only the quoted/replied content
--   5. Thread hash: Conversation thread identification
--   6. Recipient set hash: Normalized recipient grouping
--
-- Design Philosophy:
--   - Emails are deduplicated based on normalized content, not raw content
--   - URL and email placeholders prevent false negatives from tracking links
--   - Multiple hash types enable different deduplication strategies
--   - Groups maintain linkage while preserving all copies
--
-- Prerequisites:
--   - Migration 001 (classified_emails table)
-- ============================================================================

BEGIN;

-- ============================================================================
-- Table: email_duplicate_groups
-- Groups emails with identical content fingerprints
-- ============================================================================

CREATE TABLE IF NOT EXISTS email_duplicate_groups (
    id SERIAL PRIMARY KEY,

    -- The normalized content fingerprint that identifies this group
    content_fingerprint VARCHAR(64) NOT NULL UNIQUE,

    -- The first email found with this fingerprint (canonical)
    primary_email_id INTEGER NOT NULL REFERENCES classified_emails(id),

    -- Count of emails in this group
    member_count INTEGER DEFAULT 1,

    -- Temporal bounds
    first_seen TIMESTAMP WITH TIME ZONE,
    last_seen TIMESTAMP WITH TIME ZONE,

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),

    -- Track normalization algorithm version
    normalization_version INTEGER DEFAULT 5
);

-- Indexes for duplicate groups
CREATE INDEX IF NOT EXISTS idx_duplicate_groups_fingerprint
    ON email_duplicate_groups(content_fingerprint);
CREATE INDEX IF NOT EXISTS idx_duplicate_groups_primary_email
    ON email_duplicate_groups(primary_email_id);
CREATE INDEX IF NOT EXISTS idx_duplicate_groups_member_count
    ON email_duplicate_groups(member_count DESC);

-- ============================================================================
-- Add foreign key to classified_emails (if not exists)
-- ============================================================================

-- Note: The duplicate_group_id column was created in migration 001
-- Here we just ensure the FK constraint exists
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.table_constraints
        WHERE constraint_name = 'fk_classified_emails_duplicate_group'
    ) THEN
        ALTER TABLE classified_emails
        ADD CONSTRAINT fk_classified_emails_duplicate_group
        FOREIGN KEY (duplicate_group_id) REFERENCES email_duplicate_groups(id)
        ON DELETE SET NULL;
    END IF;
END $$;

-- ============================================================================
-- Table: email_fingerprints_v2
-- Advanced fingerprinting with multiple hash types
--
-- This table stores detailed fingerprint information for each email,
-- enabling sophisticated deduplication strategies beyond simple content matching.
-- ============================================================================

CREATE TABLE IF NOT EXISTS email_fingerprints_v2 (
    -- Link to source email
    email_id INTEGER PRIMARY KEY REFERENCES classified_emails(id) ON DELETE CASCADE,

    -- Content hashes
    new_content_hash VARCHAR(64),      -- Hash of new content only (excludes quoted)
    quoted_content_hash VARCHAR(64),   -- Hash of quoted content only
    full_content_hash VARCHAR(64),     -- Hash of complete normalized content

    -- Structural hashes
    structure_hash VARCHAR(64),        -- Hash of email structure/layout
    thread_hash VARCHAR(64),           -- Thread identification hash
    recipient_set_hash VARCHAR(64),    -- Hash of normalized recipient set

    -- Content analysis
    has_meaningful_new_content BOOLEAN DEFAULT TRUE,
    new_content_intent VARCHAR(50),    -- fyi, request, response, forward, etc.
    email_type VARCHAR(20) DEFAULT 'original',  -- original, reply, forward

    -- Confidence score for parsing accuracy
    parsing_confidence FLOAT DEFAULT 1.0,

    -- Canonical tracking
    is_canonical BOOLEAN DEFAULT TRUE,
    canonical_email_id INTEGER,        -- Points to canonical if this is a duplicate

    -- Version tracking
    fingerprint_version INTEGER DEFAULT 5,

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- Indexes for fingerprints
CREATE INDEX IF NOT EXISTS idx_fingerprints_v2_full_content
    ON email_fingerprints_v2(full_content_hash);
CREATE INDEX IF NOT EXISTS idx_fingerprints_v2_new_content
    ON email_fingerprints_v2(new_content_hash);
CREATE INDEX IF NOT EXISTS idx_fingerprints_v2_structure
    ON email_fingerprints_v2(structure_hash);
CREATE INDEX IF NOT EXISTS idx_fingerprints_v2_thread
    ON email_fingerprints_v2(thread_hash);

-- Composite index for common deduplication query
CREATE INDEX IF NOT EXISTS idx_fingerprints_v2_composite
    ON email_fingerprints_v2(full_content_hash, structure_hash);

-- ============================================================================
-- Trigger: Update duplicate group statistics
-- Automatically maintains member_count and temporal bounds
-- ============================================================================

CREATE OR REPLACE FUNCTION update_duplicate_group_stats()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'INSERT' OR TG_OP = 'UPDATE' THEN
        IF NEW.duplicate_group_id IS NOT NULL THEN
            UPDATE email_duplicate_groups
            SET
                member_count = (
                    SELECT COUNT(*)
                    FROM classified_emails
                    WHERE duplicate_group_id = NEW.duplicate_group_id
                ),
                last_seen = GREATEST(
                    last_seen,
                    (SELECT MAX(date_sent)
                     FROM classified_emails
                     WHERE duplicate_group_id = NEW.duplicate_group_id)
                ),
                updated_at = NOW()
            WHERE id = NEW.duplicate_group_id;
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Apply trigger
DROP TRIGGER IF EXISTS maintain_duplicate_group_stats ON classified_emails;
CREATE TRIGGER maintain_duplicate_group_stats
    AFTER INSERT OR UPDATE OF duplicate_group_id ON classified_emails
    FOR EACH ROW
    WHEN (NEW.duplicate_group_id IS NOT NULL)
    EXECUTE FUNCTION update_duplicate_group_stats();

-- ============================================================================
-- Trigger: Update timestamp on duplicate groups
-- ============================================================================

CREATE OR REPLACE FUNCTION update_duplicate_group_timestamp()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS update_email_duplicate_groups_timestamp ON email_duplicate_groups;
CREATE TRIGGER update_email_duplicate_groups_timestamp
    BEFORE UPDATE ON email_duplicate_groups
    FOR EACH ROW
    EXECUTE FUNCTION update_duplicate_group_timestamp();

-- ============================================================================
-- View: email_duplicate_analysis
-- Easy analysis of duplicate email groups
-- ============================================================================

CREATE OR REPLACE VIEW email_duplicate_analysis AS
SELECT
    edg.id AS group_id,
    edg.content_fingerprint,
    edg.member_count,
    edg.first_seen,
    edg.last_seen,
    ce_primary.subject AS primary_subject,
    ce_primary.sender_email AS primary_sender,
    ce_primary.date_sent AS primary_date,
    ARRAY_AGG(DISTINCT ce_all.sender_email) AS all_senders,
    ARRAY_AGG(DISTINCT ce_all.subject) AS all_subjects
FROM email_duplicate_groups edg
JOIN classified_emails ce_primary ON edg.primary_email_id = ce_primary.id
JOIN classified_emails ce_all ON ce_all.duplicate_group_id = edg.id
GROUP BY
    edg.id,
    edg.content_fingerprint,
    edg.member_count,
    edg.first_seen,
    edg.last_seen,
    ce_primary.subject,
    ce_primary.sender_email,
    ce_primary.date_sent
HAVING edg.member_count > 1
ORDER BY edg.member_count DESC;

-- ============================================================================
-- Comments
-- ============================================================================

COMMENT ON TABLE email_duplicate_groups IS
'Groups of emails with identical normalized content. The primary_email_id
points to the canonical (first-seen) copy. Used for deduplication in search
results and analytics.';

COMMENT ON TABLE email_fingerprints_v2 IS
'Advanced multi-hash fingerprints for each email. Enables different
deduplication strategies: content-based, structure-based, and thread-based.';

COMMENT ON COLUMN email_fingerprints_v2.new_content_hash IS
'SHA-256 hash of only the new content in the email, excluding quoted text
from previous messages in the thread.';

COMMENT ON COLUMN email_fingerprints_v2.has_meaningful_new_content IS
'Whether the email contains meaningful new content beyond just forwarding
or brief acknowledgments like "FYI" or "Thanks".';

COMMENT ON VIEW email_duplicate_analysis IS
'Aggregated view of duplicate email groups for analysis and debugging.
Shows all senders and subjects within each duplicate group.';

COMMIT;
