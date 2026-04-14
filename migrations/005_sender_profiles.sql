-- ============================================================================
-- Migration 005: Sender Profiles
-- Email Ingestion Data Warehouse
--
-- This migration creates the sender_profiles table for aggregated sender
-- intelligence. This is a key table for the AI-powered email workflows.
--
-- Design Philosophy:
--   - Pre-computed statistics avoid expensive aggregations at query time
--   - Classification flags enable rule-based routing
--   - JSONB fields allow flexible metadata without schema changes
--   - Fingerprint as PK enables efficient joins with email_participants
--
-- Use Cases:
--   - Email triage prioritization
--   - Sender classification for agent routing
--   - Relationship tracking for personalized responses
--   - Network analysis across organizations
--
-- Prerequisites:
--   - Migration 001 (classified_emails table)
--   - Migration 004 (email_participants table)
-- ============================================================================

BEGIN;

-- ============================================================================
-- Table: sender_profiles
-- Aggregated intelligence about email senders
-- ============================================================================

CREATE TABLE IF NOT EXISTS sender_profiles (
    -- Primary key is the MD5 fingerprint of the email
    fingerprint VARCHAR(32) PRIMARY KEY,

    -- Core identification
    email VARCHAR(255) UNIQUE NOT NULL,
    name TEXT,
    domain VARCHAR(255),
    organization VARCHAR(255),
    profile_type VARCHAR(50),  -- individual, organization, automated, newsletter

    -- Classification flags (used for routing and prioritization)
    is_journalist BOOLEAN DEFAULT FALSE,
    is_sales BOOLEAN DEFAULT FALSE,
    is_government BOOLEAN DEFAULT FALSE,
    is_media BOOLEAN DEFAULT FALSE,
    is_personal BOOLEAN DEFAULT FALSE,
    is_newsletter BOOLEAN DEFAULT FALSE,

    -- Volume statistics
    email_count INTEGER DEFAULT 0,
    thread_count INTEGER DEFAULT 0,

    -- Role-specific counts
    total_as_sender INTEGER DEFAULT 0,
    total_as_recipient INTEGER DEFAULT 0,
    total_as_cc INTEGER DEFAULT 0,
    total_as_bcc INTEGER DEFAULT 0,

    -- Temporal statistics
    first_seen TIMESTAMP WITH TIME ZONE,
    last_seen TIMESTAMP WITH TIME ZONE,
    days_active INTEGER DEFAULT 0,

    -- First/last by role
    first_email_as_sender TIMESTAMP WITH TIME ZONE,
    last_email_as_sender TIMESTAMP WITH TIME ZONE,
    first_email_as_recipient TIMESTAMP WITH TIME ZONE,
    last_email_as_recipient TIMESTAMP WITH TIME ZONE,

    -- Computed importance metrics
    avg_importance FLOAT,
    influence_score FLOAT,

    -- Network analysis
    government_interactions INTEGER DEFAULT 0,
    media_interactions INTEGER DEFAULT 0,
    journalist_interactions INTEGER DEFAULT 0,

    -- Flexible metadata (JSONB for extensibility)
    topics TEXT[],                    -- Topics this sender discusses
    mentioned_entities JSONB,         -- Entities mentioned by/to this sender
    classifications JSONB,            -- Full classification metadata
    role_distribution JSONB,          -- Breakdown of sender/recipient roles
    communication_network JSONB,      -- Contact patterns
    frequent_contacts JSONB,          -- Most common correspondents
    full_profile JSONB,               -- Complete profile data (extensible)

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- ============================================================================
-- Indexes for sender_profiles
-- ============================================================================

-- Email lookup
CREATE INDEX IF NOT EXISTS idx_sender_profiles_email
    ON sender_profiles(email);

-- Domain-based queries
CREATE INDEX IF NOT EXISTS idx_sender_profiles_domain
    ON sender_profiles(domain);

-- Classification-based queries
CREATE INDEX IF NOT EXISTS idx_sender_profiles_journalist
    ON sender_profiles(is_journalist) WHERE is_journalist = TRUE;
CREATE INDEX IF NOT EXISTS idx_sender_profiles_government
    ON sender_profiles(is_government) WHERE is_government = TRUE;
CREATE INDEX IF NOT EXISTS idx_sender_profiles_media
    ON sender_profiles(is_media) WHERE is_media = TRUE;
CREATE INDEX IF NOT EXISTS idx_sender_profiles_sales
    ON sender_profiles(is_sales) WHERE is_sales = TRUE;
CREATE INDEX IF NOT EXISTS idx_sender_profiles_newsletter
    ON sender_profiles(is_newsletter) WHERE is_newsletter = TRUE;

-- Volume-based ranking
CREATE INDEX IF NOT EXISTS idx_sender_profiles_email_count
    ON sender_profiles(email_count DESC);
CREATE INDEX IF NOT EXISTS idx_sender_profiles_influence
    ON sender_profiles(influence_score DESC NULLS LAST);

-- Recency-based queries
CREATE INDEX IF NOT EXISTS idx_sender_profiles_last_seen
    ON sender_profiles(last_seen DESC);

-- ============================================================================
-- Trigger: Update timestamp
-- ============================================================================

DROP TRIGGER IF EXISTS update_sender_profiles_timestamp ON sender_profiles;
CREATE TRIGGER update_sender_profiles_timestamp
    BEFORE UPDATE ON sender_profiles
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();

-- ============================================================================
-- View: active_senders
-- Senders with recent activity
-- ============================================================================

CREATE OR REPLACE VIEW active_senders AS
SELECT
    sp.*,
    EXTRACT(DAY FROM NOW() - sp.last_seen) AS days_since_last_email
FROM sender_profiles sp
WHERE sp.last_seen >= NOW() - INTERVAL '30 days'
ORDER BY sp.last_seen DESC;

-- ============================================================================
-- View: high_priority_senders
-- Senders flagged for prioritization
-- ============================================================================

CREATE OR REPLACE VIEW high_priority_senders AS
SELECT
    fingerprint,
    email,
    name,
    organization,
    email_count,
    influence_score,
    CASE
        WHEN is_journalist THEN 'journalist'
        WHEN is_government THEN 'government'
        WHEN is_media THEN 'media'
        ELSE 'other'
    END AS priority_reason,
    last_seen
FROM sender_profiles
WHERE is_journalist OR is_government OR is_media OR influence_score > 50
ORDER BY influence_score DESC NULLS LAST;

-- ============================================================================
-- Function: Get relationship type based on interaction count
-- Used for categorizing sender relationships
-- ============================================================================

CREATE OR REPLACE FUNCTION get_relationship_type(interaction_count INTEGER)
RETURNS VARCHAR(50) AS $$
BEGIN
    IF interaction_count = 0 THEN
        RETURN 'first_contact';
    ELSIF interaction_count < 5 THEN
        RETURN 'new';
    ELSIF interaction_count < 20 THEN
        RETURN 'established';
    ELSE
        RETURN 'frequent';
    END IF;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- ============================================================================
-- Comments
-- ============================================================================

COMMENT ON TABLE sender_profiles IS
'Aggregated intelligence about email senders. Pre-computed statistics enable
fast queries for email triage and agent routing. Classification flags are
used to route emails to appropriate agents (journalist, sales, etc.).';

COMMENT ON COLUMN sender_profiles.fingerprint IS
'MD5 hash of the lowercased email address. Primary key for efficient
joins with email_participants table.';

COMMENT ON COLUMN sender_profiles.influence_score IS
'Computed influence metric (0-100) based on email volume, response rates,
network position, and classification flags.';

COMMENT ON COLUMN sender_profiles.full_profile IS
'JSONB field for storing complete profile data. Allows schema evolution
without migrations. Used for detailed sender analysis.';

COMMENT ON VIEW high_priority_senders IS
'Senders that should receive prioritized handling: journalists, government
officials, media contacts, and high-influence individuals.';

COMMIT;
