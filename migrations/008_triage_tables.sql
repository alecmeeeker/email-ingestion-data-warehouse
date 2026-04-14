-- ============================================================================
-- Migration 008: Email Assistant Triage Tables
-- Email Ingestion Data Warehouse
--
-- This migration creates tables for the optional Email Assistant module,
-- which uses LLMs to triage emails into actionable categories.
--
-- Design Philosophy:
--   - Binary triage decision: "Does this thread require action?"
--   - Batch processing for cost efficiency
--   - Human override capability for corrections
--   - Token tracking for cost analysis
--   - Category-based routing (skip, notify, respond)
--
-- Use Cases:
--   - Inbox zero workflows
--   - Priority email identification
--   - Automated response drafting
--   - Email-to-task conversion
--
-- Prerequisites:
--   - Migration 001 (classified_emails table)
-- ============================================================================

BEGIN;

-- ============================================================================
-- Table: ea_triage_batches
-- Tracks batch processing jobs for email triage
-- ============================================================================

CREATE TABLE IF NOT EXISTS ea_triage_batches (
    id SERIAL PRIMARY KEY,
    batch_id VARCHAR(36) UNIQUE DEFAULT gen_random_uuid()::text,

    -- Processing scope
    total_threads INTEGER NOT NULL DEFAULT 0,
    date_range_start TIMESTAMP WITH TIME ZONE,
    date_range_end TIMESTAMP WITH TIME ZONE,

    -- Progress tracking
    status VARCHAR(30) NOT NULL DEFAULT 'pending',
    -- Values: pending, processing, completed, failed, cancelled

    threads_processed INTEGER NOT NULL DEFAULT 0,
    threads_action_required INTEGER NOT NULL DEFAULT 0,
    threads_no_action INTEGER NOT NULL DEFAULT 0,
    threads_failed INTEGER NOT NULL DEFAULT 0,

    -- Model configuration
    model_provider VARCHAR(50),  -- gemini, openai, openrouter
    model_name VARCHAR(100),

    -- Token tracking (for cost analysis)
    total_input_tokens BIGINT DEFAULT 0,
    total_output_tokens BIGINT DEFAULT 0,

    -- Timing
    started_at TIMESTAMP WITH TIME ZONE,
    completed_at TIMESTAMP WITH TIME ZONE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),

    -- Error handling
    last_error TEXT,
    error_count INTEGER DEFAULT 0
);

-- Indexes
CREATE INDEX IF NOT EXISTS idx_ea_batches_status ON ea_triage_batches(status);
CREATE INDEX IF NOT EXISTS idx_ea_batches_created ON ea_triage_batches(created_at DESC);

-- ============================================================================
-- Table: ea_thread_triage
-- Per-thread binary triage result
-- ============================================================================

CREATE TABLE IF NOT EXISTS ea_thread_triage (
    id SERIAL PRIMARY KEY,
    thread_id VARCHAR(255) NOT NULL,
    batch_id VARCHAR(36) REFERENCES ea_triage_batches(batch_id) ON DELETE SET NULL,

    -- THE BINARY DECISION
    requires_action BOOLEAN NOT NULL,

    -- 3-tier category for routing
    triage_category VARCHAR(20),  -- skip, notify, respond

    -- Thread metadata (from email analysis)
    thread_email_count INTEGER,
    latest_email_date TIMESTAMP WITH TIME ZONE,
    oldest_email_date TIMESTAMP WITH TIME ZONE,
    primary_sender_email VARCHAR(255),
    primary_sender_fingerprint VARCHAR(32),
    has_alec_reply BOOLEAN DEFAULT FALSE,

    -- Processing metadata
    model_used VARCHAR(100),
    input_tokens INTEGER,
    output_tokens INTEGER,
    processing_ms INTEGER,
    processed_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),

    -- Comparison model (for A/B testing)
    gemini_triage_category VARCHAR(20),

    -- Human override capability
    human_override BOOLEAN,
    override_by VARCHAR(100),
    override_at TIMESTAMP WITH TIME ZONE,
    override_reason TEXT,

    -- Pre-orchestrator status
    pre_orch_status VARCHAR(30),  -- pending, spam, muted, orchestrator, archived

    -- One triage per thread
    CONSTRAINT uq_ea_thread_triage_thread UNIQUE(thread_id)
);

-- Indexes
CREATE INDEX IF NOT EXISTS idx_ea_triage_requires_action ON ea_thread_triage(requires_action);
CREATE INDEX IF NOT EXISTS idx_ea_triage_category ON ea_thread_triage(triage_category);
CREATE INDEX IF NOT EXISTS idx_ea_triage_batch ON ea_thread_triage(batch_id);
CREATE INDEX IF NOT EXISTS idx_ea_triage_date ON ea_thread_triage(latest_email_date DESC);
CREATE INDEX IF NOT EXISTS idx_ea_triage_sender ON ea_thread_triage(primary_sender_fingerprint);
CREATE INDEX IF NOT EXISTS idx_ea_triage_processed ON ea_thread_triage(processed_at DESC);

-- Partial indexes for common queries
CREATE INDEX IF NOT EXISTS idx_ea_triage_actionable
    ON ea_thread_triage(latest_email_date DESC)
    WHERE requires_action = TRUE;

CREATE INDEX IF NOT EXISTS idx_ea_triage_overridden
    ON ea_thread_triage(override_at DESC)
    WHERE human_override IS NOT NULL;

-- ============================================================================
-- Table: ea_email_drafts
-- Draft responses for human review before sending
-- ============================================================================

CREATE TABLE IF NOT EXISTS ea_email_drafts (
    id SERIAL PRIMARY KEY,
    draft_uuid UUID DEFAULT gen_random_uuid() UNIQUE NOT NULL,

    -- Source linkage
    thread_id VARCHAR(255) NOT NULL,
    triage_id INTEGER REFERENCES ea_thread_triage(id),

    -- Draft metadata
    draft_type VARCHAR(50) NOT NULL,
    -- Types: response, new_email, calendar_invite, add_calendar_event,
    --        send_calendar_invite, execute_rsvp, question, meeting_assistant, ignore

    status VARCHAR(50) DEFAULT 'pending_review',
    -- Status: pending_review, question_pending, approved, rejected, sent, revised

    -- Content
    content TEXT NOT NULL,
    recipients JSONB DEFAULT '[]',
    new_recipients JSONB DEFAULT '[]',
    subject VARCHAR(500),

    -- Calendar fields
    meeting_title VARCHAR(500),
    meeting_start_time TIMESTAMPTZ,
    meeting_end_time TIMESTAMPTZ,
    meeting_attendees JSONB DEFAULT '[]',

    -- Question handling
    question_content TEXT,
    question_answered BOOLEAN DEFAULT FALSE,
    question_answer TEXT,

    -- Context snapshot
    sender_email VARCHAR(255),
    sender_name VARCHAR(255),
    thread_context TEXT,
    sender_context JSONB,
    enrichment_context JSONB,

    -- LLM metadata
    model_used VARCHAR(100),
    input_tokens INTEGER,
    output_tokens INTEGER,
    processing_ms INTEGER,
    conversation_messages JSONB DEFAULT '[]',
    all_tool_calls JSONB DEFAULT '[]',
    actions_executed JSONB DEFAULT '[]',

    -- RSVP handling
    calendar_event_id VARCHAR(255),
    rsvp_status VARCHAR(50),
    rsvp_url VARCHAR(500),

    -- Human review
    reviewed_by VARCHAR(100),
    reviewed_at TIMESTAMPTZ,
    review_notes TEXT,
    revised_content TEXT,

    -- Timestamps
    created_at TIMESTAMPTZ DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMPTZ DEFAULT CURRENT_TIMESTAMP,
    sent_at TIMESTAMPTZ,
    gmail_message_id VARCHAR(255),
    gmail_thread_id VARCHAR(255),

    -- Constraints
    CONSTRAINT valid_draft_type CHECK (draft_type IN (
        'response', 'new_email', 'calendar_invite', 'add_calendar_event',
        'send_calendar_invite', 'execute_rsvp', 'question', 'meeting_assistant', 'ignore'
    )),
    CONSTRAINT valid_status CHECK (status IN (
        'pending_review', 'question_pending', 'approved', 'rejected', 'sent', 'revised'
    ))
);

-- Indexes
CREATE INDEX IF NOT EXISTS idx_ea_drafts_status ON ea_email_drafts(status);
CREATE INDEX IF NOT EXISTS idx_ea_drafts_thread ON ea_email_drafts(thread_id);
CREATE INDEX IF NOT EXISTS idx_ea_drafts_pending ON ea_email_drafts(created_at) WHERE status = 'pending_review';
CREATE INDEX IF NOT EXISTS idx_ea_drafts_question ON ea_email_drafts(created_at) WHERE status = 'question_pending';
CREATE INDEX IF NOT EXISTS idx_ea_drafts_sender ON ea_email_drafts(sender_email);
CREATE INDEX IF NOT EXISTS idx_ea_drafts_type ON ea_email_drafts(draft_type);

-- ============================================================================
-- Views
-- ============================================================================

CREATE OR REPLACE VIEW ea_triage_stats AS
SELECT
    COUNT(*) AS total_triaged,
    COUNT(*) FILTER (WHERE requires_action = TRUE) AS action_required,
    COUNT(*) FILTER (WHERE requires_action = FALSE) AS no_action,
    COUNT(*) FILTER (WHERE human_override IS NOT NULL) AS manually_reviewed,
    MIN(latest_email_date) AS oldest_thread,
    MAX(latest_email_date) AS newest_thread,
    (SELECT COUNT(DISTINCT thread_id) FROM classified_emails WHERE thread_id IS NOT NULL) AS total_threads_in_corpus,
    (SELECT COUNT(DISTINCT thread_id) FROM classified_emails WHERE thread_id IS NOT NULL) - COUNT(*) AS threads_remaining
FROM ea_thread_triage;

CREATE OR REPLACE VIEW ea_actionable_threads AS
SELECT
    t.id,
    t.thread_id,
    t.requires_action,
    t.triage_category,
    t.latest_email_date,
    t.thread_email_count,
    t.primary_sender_email,
    t.has_alec_reply,
    t.processed_at,
    t.human_override,
    ce.subject AS latest_subject,
    ce.sender_name AS latest_sender_name
FROM ea_thread_triage t
LEFT JOIN LATERAL (
    SELECT subject, sender_name
    FROM classified_emails
    WHERE thread_id = t.thread_id
    ORDER BY date_sent DESC
    LIMIT 1
) ce ON true
WHERE t.requires_action = TRUE
ORDER BY t.latest_email_date DESC;

CREATE OR REPLACE VIEW ea_draft_stats AS
SELECT
    COUNT(*) AS total_drafts,
    COUNT(*) FILTER (WHERE status = 'pending_review') AS pending_review,
    COUNT(*) FILTER (WHERE status = 'question_pending') AS awaiting_answer,
    COUNT(*) FILTER (WHERE status = 'approved') AS approved,
    COUNT(*) FILTER (WHERE status = 'sent') AS sent,
    COUNT(*) FILTER (WHERE status = 'rejected') AS rejected,
    COUNT(*) FILTER (WHERE draft_type = 'response') AS response_drafts,
    COUNT(*) FILTER (WHERE draft_type = 'question') AS question_drafts,
    COUNT(*) FILTER (WHERE draft_type = 'calendar_invite') AS calendar_drafts,
    SUM(input_tokens) AS total_input_tokens,
    SUM(output_tokens) AS total_output_tokens,
    AVG(processing_ms)::INTEGER AS avg_processing_ms
FROM ea_email_drafts;

-- ============================================================================
-- Comments
-- ============================================================================

COMMENT ON TABLE ea_triage_batches IS
'Tracks batch processing jobs for email triage. Each batch processes a set
of threads through LLM classification.';

COMMENT ON TABLE ea_thread_triage IS
'Per-thread binary triage result. requires_action answers: Does this thread
need follow-up action? triage_category provides routing (skip/notify/respond).';

COMMENT ON TABLE ea_email_drafts IS
'Draft responses generated by the Email Assistant for human review.
Supports response drafting, calendar invites, and question handling.';

COMMIT;
