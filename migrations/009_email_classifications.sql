-- ============================================================================
-- Migration 009: Email Classifications
-- Email Ingestion Data Warehouse
--
-- This migration creates tables for storing LLM-generated email classifications.
-- Emails are classified into 16 categories using Gemini or similar models.
--
-- Design Philosophy:
--   - Deterministic rules bypass LLM for obvious cases (saves tokens)
--   - Multiple classifications per email (with confidence scores)
--   - Classification history enables reprocessing with new models
--   - Pipeline context supports multi-stage processing
--
-- Categories:
--   - editorial_collaboration, freelance_pitch, story_lead_or_tip
--   - opinion_or_letter_to_editor, press_release, strategic_partnership
--   - legal_or_corporate, sales_or_advertising_inquiry, human_resources
--   - financial_admin, community_event_listing, customer_service_or_feedback
--   - public_or_legal_notice, internal_communication, general_inquiry
--   - marketing_or_newsletter
--
-- Prerequisites:
--   - Migration 001 (classified_emails table)
-- ============================================================================

BEGIN;

-- ============================================================================
-- Table: email_classifications
-- LLM-generated classifications for emails
-- ============================================================================

CREATE TABLE IF NOT EXISTS email_classifications (
    id SERIAL PRIMARY KEY,

    -- Link to source email
    email_id INTEGER NOT NULL REFERENCES classified_emails(id) ON DELETE CASCADE,

    -- Classification result
    classification_type VARCHAR(100) NOT NULL,
    confidence_score FLOAT,

    -- Classification method
    classification_method VARCHAR(50),  -- llm, deterministic, hybrid

    -- Model tracking
    model_used VARCHAR(100),
    model_version VARCHAR(50),

    -- Timing
    processing_ms INTEGER,
    classified_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),

    -- Raw LLM response (for debugging)
    raw_response JSONB,

    -- One classification per type per email
    CONSTRAINT uq_email_classification UNIQUE(email_id, classification_type)
);

-- Indexes
CREATE INDEX IF NOT EXISTS idx_email_classifications_email
    ON email_classifications(email_id);
CREATE INDEX IF NOT EXISTS idx_email_classifications_type
    ON email_classifications(classification_type);
CREATE INDEX IF NOT EXISTS idx_email_classifications_confidence
    ON email_classifications(confidence_score DESC);

-- ============================================================================
-- Table: pipeline_context_enrichment
-- Extended context for pipeline processing
-- ============================================================================

CREATE TABLE IF NOT EXISTS pipeline_context_enrichment (
    id SERIAL PRIMARY KEY,

    -- Link to source email
    email_id INTEGER UNIQUE NOT NULL REFERENCES classified_emails(id) ON DELETE CASCADE,

    -- Pipeline type assignment
    pipeline_types TEXT[],
    primary_pipeline VARCHAR(100),

    -- Story extraction (for journalism pipeline)
    story_extraction JSONB,  -- 5Ws, angles, sources
    story_score FLOAT,
    is_story_candidate BOOLEAN DEFAULT FALSE,

    -- Sales pipeline context
    sales_opportunity JSONB,
    sales_score FLOAT,

    -- Event pipeline context
    event_extraction JSONB,
    has_events BOOLEAN DEFAULT FALSE,

    -- Entity extraction summary
    extracted_entities JSONB,
    entity_count INTEGER DEFAULT 0,

    -- Processing metadata
    enrichment_version INTEGER DEFAULT 1,
    enriched_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- Indexes
CREATE INDEX IF NOT EXISTS idx_pipeline_context_email
    ON pipeline_context_enrichment(email_id);
CREATE INDEX IF NOT EXISTS idx_pipeline_context_primary
    ON pipeline_context_enrichment(primary_pipeline);
CREATE INDEX IF NOT EXISTS idx_pipeline_context_story
    ON pipeline_context_enrichment(is_story_candidate)
    WHERE is_story_candidate = TRUE;
CREATE INDEX IF NOT EXISTS idx_pipeline_context_events
    ON pipeline_context_enrichment(has_events)
    WHERE has_events = TRUE;

-- ============================================================================
-- Table: deterministic_filter_log
-- Tracks emails that bypassed LLM via deterministic rules
-- ============================================================================

CREATE TABLE IF NOT EXISTS deterministic_filter_log (
    id SERIAL PRIMARY KEY,

    -- Link to source email
    email_id INTEGER NOT NULL REFERENCES classified_emails(id) ON DELETE CASCADE,

    -- Filter result
    filter_rule VARCHAR(100) NOT NULL,
    assigned_classification VARCHAR(100) NOT NULL,
    filter_confidence FLOAT DEFAULT 1.0,

    -- Matching details
    match_reason TEXT,
    matched_pattern TEXT,

    -- Audit
    filtered_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- Indexes
CREATE INDEX IF NOT EXISTS idx_filter_log_email
    ON deterministic_filter_log(email_id);
CREATE INDEX IF NOT EXISTS idx_filter_log_rule
    ON deterministic_filter_log(filter_rule);

-- ============================================================================
-- Views
-- ============================================================================

-- Classification distribution
CREATE OR REPLACE VIEW classification_distribution AS
SELECT
    classification_type,
    COUNT(*) AS email_count,
    AVG(confidence_score) AS avg_confidence,
    COUNT(*) FILTER (WHERE classification_method = 'deterministic') AS deterministic_count,
    COUNT(*) FILTER (WHERE classification_method = 'llm') AS llm_count
FROM email_classifications
GROUP BY classification_type
ORDER BY email_count DESC;

-- Story candidates view
CREATE OR REPLACE VIEW story_candidates AS
SELECT
    ce.id AS email_id,
    ce.subject,
    ce.sender_email,
    ce.sender_name,
    ce.date_sent,
    ce.snippet,
    pce.story_extraction,
    pce.story_score,
    pce.pipeline_types
FROM classified_emails ce
JOIN pipeline_context_enrichment pce ON ce.id = pce.email_id
WHERE pce.is_story_candidate = TRUE
ORDER BY pce.story_score DESC NULLS LAST, ce.date_sent DESC;

-- ============================================================================
-- Trigger: Update timestamp
-- ============================================================================

DROP TRIGGER IF EXISTS update_pipeline_context_timestamp ON pipeline_context_enrichment;
CREATE TRIGGER update_pipeline_context_timestamp
    BEFORE UPDATE ON pipeline_context_enrichment
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();

-- ============================================================================
-- Comments
-- ============================================================================

COMMENT ON TABLE email_classifications IS
'LLM-generated classifications for emails. Each email can have multiple
classifications with confidence scores. Supports both LLM and deterministic
classification methods.';

COMMENT ON TABLE pipeline_context_enrichment IS
'Extended context for multi-pipeline processing. Stores story extraction,
sales opportunity scoring, and event detection results.';

COMMENT ON TABLE deterministic_filter_log IS
'Audit log of emails that bypassed LLM classification via deterministic
rules. Used for analyzing rule effectiveness and debugging.';

COMMENT ON VIEW story_candidates IS
'Emails identified as potential story leads for the journalism pipeline.
Ranked by story_score and recency.';

COMMIT;
