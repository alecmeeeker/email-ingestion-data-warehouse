-- ============================================================================
-- Migration 006: URL Context Tables
-- Email Ingestion Data Warehouse
--
-- This migration creates tables for extracting and storing URLs from emails.
-- URLs are valuable for:
--   - Understanding what content senders are sharing
--   - Building a corpus of relevant links for research
--   - Detecting patterns in link sharing (newsletters, press releases)
--   - Scraping linked content for additional context
--
-- Design Philosophy:
--   - URLs are normalized and deduplicated by SHA-256 hash
--   - Join table preserves context (anchor text, surrounding text)
--   - Scrape status tracking enables incremental content fetching
--
-- Prerequisites:
--   - Migration 001 (classified_emails table)
-- ============================================================================

BEGIN;

-- ============================================================================
-- Table: urls
-- Deduplicated URL storage with metadata
-- ============================================================================

CREATE TABLE IF NOT EXISTS urls (
    id SERIAL PRIMARY KEY,

    -- URL identification
    url_hash VARCHAR(64) UNIQUE NOT NULL,  -- SHA-256 of normalized URL
    url TEXT NOT NULL,

    -- Parsed URL components
    scheme VARCHAR(10),     -- http, https, mailto, etc.
    domain VARCHAR(255),    -- Extracted domain
    path TEXT,              -- URL path

    -- URL classification
    url_type VARCHAR(50),   -- article, document, image, social, video, etc.

    -- Scraping status (for future content fetching)
    scrape_status VARCHAR(20) DEFAULT 'pending',  -- pending, scraped, failed, skipped
    scraped_at TIMESTAMP WITH TIME ZONE,
    scrape_error TEXT,

    -- Scraped content (optional)
    page_title TEXT,
    page_description TEXT,
    page_content TEXT,

    -- Temporal tracking
    first_seen TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    last_seen TIMESTAMP WITH TIME ZONE DEFAULT NOW(),

    -- Occurrence count
    total_occurrences INTEGER DEFAULT 1,

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

-- ============================================================================
-- Indexes for urls
-- ============================================================================

CREATE INDEX IF NOT EXISTS idx_urls_hash
    ON urls(url_hash);
CREATE INDEX IF NOT EXISTS idx_urls_domain
    ON urls(domain);
CREATE INDEX IF NOT EXISTS idx_urls_type
    ON urls(url_type);
CREATE INDEX IF NOT EXISTS idx_urls_scrape_status
    ON urls(scrape_status);
CREATE INDEX IF NOT EXISTS idx_urls_first_seen
    ON urls(first_seen DESC);

-- Partial index for pending scrapes
CREATE INDEX IF NOT EXISTS idx_urls_pending_scrape
    ON urls(created_at)
    WHERE scrape_status = 'pending';

-- ============================================================================
-- Table: email_urls
-- Join table linking emails to URLs with context
-- ============================================================================

CREATE TABLE IF NOT EXISTS email_urls (
    id SERIAL PRIMARY KEY,

    -- Links
    email_id INTEGER NOT NULL REFERENCES classified_emails(id) ON DELETE CASCADE,
    url_id INTEGER NOT NULL REFERENCES urls(id) ON DELETE CASCADE,

    -- Context from email
    anchor_text TEXT,           -- Link text if available
    surrounding_context TEXT,   -- Text around the URL
    position_in_email INTEGER,  -- Order of appearance

    -- Source tracking
    source_field VARCHAR(20),   -- body_text, body_html, subject

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),

    -- Prevent duplicate links
    CONSTRAINT uq_email_url UNIQUE(email_id, url_id)
);

-- ============================================================================
-- Indexes for email_urls
-- ============================================================================

CREATE INDEX IF NOT EXISTS idx_email_urls_email
    ON email_urls(email_id);
CREATE INDEX IF NOT EXISTS idx_email_urls_url
    ON email_urls(url_id);

-- ============================================================================
-- Trigger: Update URL occurrence count
-- ============================================================================

CREATE OR REPLACE FUNCTION update_url_occurrence_count()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        UPDATE urls
        SET
            total_occurrences = total_occurrences + 1,
            last_seen = NOW(),
            updated_at = NOW()
        WHERE id = NEW.url_id;
    ELSIF TG_OP = 'DELETE' THEN
        UPDATE urls
        SET
            total_occurrences = total_occurrences - 1,
            updated_at = NOW()
        WHERE id = OLD.url_id;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS maintain_url_occurrences ON email_urls;
CREATE TRIGGER maintain_url_occurrences
    AFTER INSERT OR DELETE ON email_urls
    FOR EACH ROW
    EXECUTE FUNCTION update_url_occurrence_count();

-- ============================================================================
-- View: popular_domains
-- Most frequently shared domains
-- ============================================================================

CREATE OR REPLACE VIEW popular_domains AS
SELECT
    domain,
    COUNT(*) AS url_count,
    SUM(total_occurrences) AS total_shares,
    COUNT(*) FILTER (WHERE url_type = 'article') AS article_count,
    MIN(first_seen) AS first_seen,
    MAX(last_seen) AS last_seen
FROM urls
WHERE domain IS NOT NULL
GROUP BY domain
ORDER BY total_shares DESC;

-- ============================================================================
-- View: unscraped_urls
-- URLs pending content fetching
-- ============================================================================

CREATE OR REPLACE VIEW unscraped_urls AS
SELECT
    u.id,
    u.url,
    u.domain,
    u.url_type,
    u.total_occurrences,
    u.first_seen,
    COUNT(eu.id) AS email_count
FROM urls u
LEFT JOIN email_urls eu ON u.id = eu.url_id
WHERE u.scrape_status = 'pending'
GROUP BY u.id
ORDER BY u.total_occurrences DESC, u.first_seen ASC;

-- ============================================================================
-- Comments
-- ============================================================================

COMMENT ON TABLE urls IS
'Deduplicated storage for URLs extracted from emails. URLs are normalized
and hashed for efficient deduplication. Supports optional content scraping.';

COMMENT ON TABLE email_urls IS
'Join table linking emails to URLs. Preserves context including anchor text
and surrounding content for understanding link purpose.';

COMMENT ON COLUMN urls.url_hash IS
'SHA-256 hash of the normalized URL. Used for deduplication across emails.';

COMMENT ON COLUMN email_urls.surrounding_context IS
'Text surrounding the URL in the email body. Useful for understanding
the context in which the link was shared.';

COMMIT;
