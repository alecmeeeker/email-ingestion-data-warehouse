-- ============================================================================
-- Migration 004: Email Participants
-- Email Ingestion Data Warehouse
--
-- This migration creates the email_participants table for normalized
-- participant records extracted from email headers.
--
-- Design Philosophy:
--   - Each email generates multiple participant records (sender, recipients, CC, BCC)
--   - Participant fingerprints enable cross-email analysis without PII in indexes
--   - Role-based tracking enables sender/recipient network analysis
--   - Domain extraction supports organizational analysis
--
-- Prerequisites:
--   - Migration 001 (classified_emails table)
-- ============================================================================

BEGIN;

-- ============================================================================
-- Table: email_participants
-- Normalized participant records from email headers
-- ============================================================================

CREATE TABLE IF NOT EXISTS email_participants (
    id SERIAL PRIMARY KEY,

    -- Link to source email
    email_id INTEGER NOT NULL REFERENCES classified_emails(id) ON DELETE CASCADE,

    -- Participant identification
    participant_email VARCHAR(255) NOT NULL,
    participant_name TEXT,
    participant_fingerprint VARCHAR(32) NOT NULL,  -- MD5 of lowercased email

    -- Role in the email
    role VARCHAR(20) NOT NULL,  -- sender, recipient, cc, bcc

    -- Domain extraction (for organizational analysis)
    participant_domain VARCHAR(255),

    -- Context from source email
    email_date TIMESTAMP WITH TIME ZONE,
    email_subject_snippet VARCHAR(100),

    -- Position tracking
    is_primary_recipient BOOLEAN DEFAULT FALSE,  -- First recipient in TO
    cc_position INTEGER,  -- Position in CC list (NULL for non-CC)

    -- Organization tracking (populated by enrichment)
    sender_organization VARCHAR(255),
    sender_classification JSONB,

    -- Pipeline classification context
    email_pipeline_types TEXT[],

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),

    -- Prevent duplicate participant entries
    CONSTRAINT uq_email_participant_role UNIQUE(email_id, participant_email, role)
);

-- ============================================================================
-- Indexes for email_participants
-- ============================================================================

-- FK lookup
CREATE INDEX IF NOT EXISTS idx_email_participants_email_id
    ON email_participants(email_id);

-- Participant queries
CREATE INDEX IF NOT EXISTS idx_email_participants_email
    ON email_participants(participant_email);
CREATE INDEX IF NOT EXISTS idx_email_participants_fingerprint
    ON email_participants(participant_fingerprint);

-- Role-based queries
CREATE INDEX IF NOT EXISTS idx_email_participants_role
    ON email_participants(role);

-- Domain analysis
CREATE INDEX IF NOT EXISTS idx_email_participants_domain
    ON email_participants(participant_domain);

-- Temporal queries
CREATE INDEX IF NOT EXISTS idx_email_participants_date
    ON email_participants(email_date DESC);

-- Sender-specific index (most common query pattern)
CREATE INDEX IF NOT EXISTS idx_email_participants_senders
    ON email_participants(participant_email)
    WHERE role = 'sender';

-- ============================================================================
-- View: participant_summary
-- Aggregated view of participant activity
-- ============================================================================

CREATE OR REPLACE VIEW participant_summary AS
SELECT
    participant_email,
    participant_fingerprint,
    participant_domain,
    MAX(participant_name) AS display_name,
    COUNT(*) AS total_appearances,
    COUNT(*) FILTER (WHERE role = 'sender') AS times_as_sender,
    COUNT(*) FILTER (WHERE role = 'recipient') AS times_as_recipient,
    COUNT(*) FILTER (WHERE role = 'cc') AS times_as_cc,
    COUNT(*) FILTER (WHERE role = 'bcc') AS times_as_bcc,
    MIN(email_date) AS first_seen,
    MAX(email_date) AS last_seen,
    COUNT(DISTINCT email_id) AS unique_emails
FROM email_participants
GROUP BY participant_email, participant_fingerprint, participant_domain;

-- ============================================================================
-- View: frequent_senders
-- Top senders by volume
-- ============================================================================

CREATE OR REPLACE VIEW frequent_senders AS
SELECT
    participant_email,
    participant_name,
    participant_domain,
    COUNT(*) AS email_count,
    MIN(email_date) AS first_email,
    MAX(email_date) AS last_email,
    COUNT(DISTINCT DATE(email_date)) AS active_days
FROM email_participants
WHERE role = 'sender'
GROUP BY participant_email, participant_name, participant_domain
ORDER BY email_count DESC;

-- ============================================================================
-- Comments
-- ============================================================================

COMMENT ON TABLE email_participants IS
'Normalized participant records extracted from email headers. Each email
generates records for sender, recipients, CC, and BCC. Enables relationship
tracking and sender profile building.';

COMMENT ON COLUMN email_participants.participant_fingerprint IS
'MD5 hash of the lowercased email address. Enables efficient lookups and
joins without exposing raw email addresses in indexes.';

COMMENT ON COLUMN email_participants.is_primary_recipient IS
'TRUE if this participant is the first recipient in the TO field.
Used for determining the primary audience of an email.';

COMMENT ON COLUMN email_participants.cc_position IS
'1-based position in the CC list. NULL for non-CC participants.
Useful for understanding organizational hierarchy in CC chains.';

COMMENT ON VIEW participant_summary IS
'Aggregated view of participant activity across all emails.
Use for building sender profiles and relationship analysis.';

COMMIT;
