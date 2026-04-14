-- ============================================================================
-- Migration 007: Email Attachments
-- Email Ingestion Data Warehouse
--
-- This migration creates tables for tracking email attachments and their
-- storage in Google Drive.
--
-- Design Philosophy:
--   - Attachments are streamed directly to Drive (no local storage)
--   - SHA-256 hash enables deduplication across emails
--   - Calendar files (ICS) receive special handling for event extraction
--   - JSONB metadata allows flexible storage of file-specific attributes
--
-- Prerequisites:
--   - Migration 001 (classified_emails table)
-- ============================================================================

BEGIN;

-- ============================================================================
-- Table: email_attachments
-- Attachment metadata and Drive storage links
-- ============================================================================

CREATE TABLE IF NOT EXISTS email_attachments (
    id SERIAL PRIMARY KEY,

    -- Link to source email
    email_id INTEGER NOT NULL REFERENCES classified_emails(id) ON DELETE CASCADE,

    -- Attachment identification
    gmail_attachment_id VARCHAR(255),  -- Gmail's attachment ID
    attachment_hash VARCHAR(64),        -- SHA-256 for deduplication

    -- File metadata
    filename TEXT NOT NULL,
    mime_type VARCHAR(255),
    size INTEGER,  -- Size in bytes

    -- Google Drive storage
    drive_file_id VARCHAR(255),
    drive_file_name TEXT,
    drive_file_type VARCHAR(50),
    drive_web_view_link TEXT,
    drive_download_link TEXT,

    -- Processing status
    upload_status VARCHAR(20) DEFAULT 'pending',  -- pending, uploaded, failed, skipped
    upload_error TEXT,
    uploaded_at TIMESTAMP WITH TIME ZONE,

    -- Calendar file handling
    is_calendar BOOLEAN DEFAULT FALSE,
    calendar_event_id VARCHAR(255),
    ics_parsed BOOLEAN DEFAULT FALSE,
    ics_parse_error TEXT,

    -- Content extraction (for text-based attachments)
    extracted_text TEXT,
    text_extraction_status VARCHAR(20),  -- pending, extracted, failed, skipped

    -- Flexible metadata
    metadata JSONB DEFAULT '{}',

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- ============================================================================
-- Indexes for email_attachments
-- ============================================================================

-- FK lookup
CREATE INDEX IF NOT EXISTS idx_email_attachments_email
    ON email_attachments(email_id);

-- Deduplication
CREATE INDEX IF NOT EXISTS idx_email_attachments_hash
    ON email_attachments(attachment_hash);

-- MIME type filtering
CREATE INDEX IF NOT EXISTS idx_email_attachments_mime
    ON email_attachments(mime_type);

-- Processing status
CREATE INDEX IF NOT EXISTS idx_email_attachments_upload_status
    ON email_attachments(upload_status);

-- Calendar files
CREATE INDEX IF NOT EXISTS idx_email_attachments_calendar
    ON email_attachments(is_calendar)
    WHERE is_calendar = TRUE;

-- Drive files
CREATE INDEX IF NOT EXISTS idx_email_attachments_drive
    ON email_attachments(drive_file_id)
    WHERE drive_file_id IS NOT NULL;

-- ============================================================================
-- Table: email_events
-- Events extracted from calendar attachments or email content
-- ============================================================================

CREATE TABLE IF NOT EXISTS email_events (
    id SERIAL PRIMARY KEY,

    -- Source tracking
    email_id INTEGER REFERENCES classified_emails(id) ON DELETE SET NULL,
    attachment_id INTEGER REFERENCES email_attachments(id) ON DELETE SET NULL,
    extraction_source VARCHAR(20),  -- ics, email_body, llm

    -- Event details
    event_name TEXT NOT NULL,
    event_description TEXT,
    event_location TEXT,

    -- Temporal
    start_time TIMESTAMP WITH TIME ZONE,
    end_time TIMESTAMP WITH TIME ZONE,
    all_day BOOLEAN DEFAULT FALSE,
    timezone VARCHAR(50),

    -- Recurrence
    is_recurring BOOLEAN DEFAULT FALSE,
    recurrence_rule TEXT,

    -- Organizer
    organizer_email VARCHAR(255),
    organizer_name TEXT,

    -- Attendees
    attendees JSONB DEFAULT '[]',

    -- Classification
    event_type VARCHAR(50),  -- meeting, conference, deadline, reminder, community
    visibility VARCHAR(20) DEFAULT 'public',  -- public, private
    priority VARCHAR(20),  -- high, medium, low

    -- Calendar integration
    calendar_uid VARCHAR(255),  -- ICS UID
    google_calendar_event_id VARCHAR(255),
    synced_to_calendar BOOLEAN DEFAULT FALSE,
    sync_error TEXT,

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- ============================================================================
-- Indexes for email_events
-- ============================================================================

CREATE INDEX IF NOT EXISTS idx_email_events_email
    ON email_events(email_id);
CREATE INDEX IF NOT EXISTS idx_email_events_start
    ON email_events(start_time);
CREATE INDEX IF NOT EXISTS idx_email_events_type
    ON email_events(event_type);
CREATE INDEX IF NOT EXISTS idx_email_events_visibility
    ON email_events(visibility);

-- Upcoming events
CREATE INDEX IF NOT EXISTS idx_email_events_upcoming
    ON email_events(start_time)
    WHERE start_time >= NOW();

-- ============================================================================
-- Table: event_flyers
-- Event promotional images uploaded to Drive
-- ============================================================================

CREATE TABLE IF NOT EXISTS event_flyers (
    id SERIAL PRIMARY KEY,

    -- Link to event
    event_id INTEGER REFERENCES email_events(id) ON DELETE CASCADE,
    email_id INTEGER REFERENCES classified_emails(id) ON DELETE SET NULL,

    -- Source attachment
    attachment_id INTEGER REFERENCES email_attachments(id) ON DELETE SET NULL,

    -- Drive storage
    drive_file_id VARCHAR(255),
    drive_web_view_link TEXT,
    s3_key TEXT,  -- Alternative storage

    -- Flyer metadata
    flyer_type VARCHAR(50),  -- poster, banner, social_graphic
    extracted_date TIMESTAMP WITH TIME ZONE,

    -- Image analysis (from LLM vision)
    extracted_text TEXT,
    extracted_details JSONB DEFAULT '{}',

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_event_flyers_event
    ON event_flyers(event_id);
CREATE INDEX IF NOT EXISTS idx_event_flyers_drive
    ON event_flyers(drive_file_id);

-- ============================================================================
-- View: attachment_summary
-- Aggregated attachment statistics
-- ============================================================================

CREATE OR REPLACE VIEW attachment_summary AS
SELECT
    mime_type,
    COUNT(*) AS total_count,
    SUM(size) AS total_size_bytes,
    COUNT(*) FILTER (WHERE upload_status = 'uploaded') AS uploaded_count,
    COUNT(*) FILTER (WHERE upload_status = 'failed') AS failed_count,
    COUNT(*) FILTER (WHERE is_calendar = TRUE) AS calendar_count
FROM email_attachments
GROUP BY mime_type
ORDER BY total_count DESC;

-- ============================================================================
-- View: upcoming_events
-- Events in the next 30 days
-- ============================================================================

CREATE OR REPLACE VIEW upcoming_events AS
SELECT
    e.*,
    ce.subject AS source_email_subject,
    ce.sender_email AS source_sender
FROM email_events e
LEFT JOIN classified_emails ce ON e.email_id = ce.id
WHERE e.start_time >= NOW()
  AND e.start_time <= NOW() + INTERVAL '30 days'
ORDER BY e.start_time ASC;

-- ============================================================================
-- Trigger: Update timestamp
-- ============================================================================

DROP TRIGGER IF EXISTS update_email_attachments_timestamp ON email_attachments;
CREATE TRIGGER update_email_attachments_timestamp
    BEFORE UPDATE ON email_attachments
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();

DROP TRIGGER IF EXISTS update_email_events_timestamp ON email_events;
CREATE TRIGGER update_email_events_timestamp
    BEFORE UPDATE ON email_events
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();

-- ============================================================================
-- Comments
-- ============================================================================

COMMENT ON TABLE email_attachments IS
'Email attachment metadata with Google Drive storage links. Attachments are
streamed directly to Drive without local storage. SHA-256 hash enables
deduplication across emails.';

COMMENT ON TABLE email_events IS
'Events extracted from calendar attachments (ICS) or email body content.
Can be synced to Google Calendar for scheduling workflows.';

COMMENT ON TABLE event_flyers IS
'Promotional images (flyers, posters) associated with events. Extracted
from email attachments and stored in Drive for use in event marketing.';

COMMIT;
