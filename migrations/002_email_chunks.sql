-- ============================================================================
-- Migration 002: Email Chunks with Vector Embeddings
-- Email Ingestion Data Warehouse
--
-- This migration creates the email_chunks table for storing semantic chunks
-- of email content with vector embeddings for RAG search.
--
-- Design Decisions:
--   - Uses all-MiniLM-L6-v2 model (384 dimensions) for CPU efficiency
--   - HNSW index for fast approximate nearest neighbor search
--   - Chunking strategy optimized for email content structure
--
-- Prerequisites:
--   - Migration 001 (classified_emails table)
--   - pgvector extension
-- ============================================================================

BEGIN;

-- Enable pgvector extension for vector similarity search
CREATE EXTENSION IF NOT EXISTS vector;

-- ============================================================================
-- Add embedding column to email_embeddings (legacy table)
-- ============================================================================

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_name = 'email_embeddings' AND column_name = 'embedding'
    ) THEN
        ALTER TABLE email_embeddings ADD COLUMN embedding VECTOR(384);
    END IF;
END $$;

-- ============================================================================
-- Table: email_chunks
-- Semantic chunks of email content with vector embeddings
--
-- Each email is split into multiple chunks (typically 2-10) based on:
--   - Paragraph boundaries
--   - Sentence boundaries for long paragraphs
--   - Maximum chunk size of ~500 characters
--   - Overlap of 50 characters for context preservation
-- ============================================================================

CREATE TABLE IF NOT EXISTS email_chunks (
    id SERIAL PRIMARY KEY,

    -- Link to source email
    email_id INTEGER NOT NULL REFERENCES classified_emails(id) ON DELETE CASCADE,

    -- Chunk position within email (0-indexed)
    chunk_index INTEGER NOT NULL,

    -- Chunk type for filtering
    chunk_type VARCHAR(50) DEFAULT 'body',  -- body, header, signature, quoted

    -- The actual chunk text
    text TEXT NOT NULL,

    -- Vector embedding (384 dimensions for all-MiniLM-L6-v2)
    -- This is the core column for semantic search
    embedding VECTOR(384),

    -- Deduplication hashes (for identifying duplicate content across emails)
    content_hash CHAR(64),     -- SHA-256 of chunk text
    quick_hash CHAR(16),       -- Fast hash for quick duplicate checks
    structure_hash CHAR(32),   -- Hash of structural features
    semantic_hash CHAR(16),    -- Hash for semantic similarity grouping

    -- Duplicate tracking
    is_duplicate BOOLEAN DEFAULT FALSE,
    original_chunk_id INTEGER REFERENCES email_chunks(id),

    -- Flexible metadata storage
    metadata JSONB DEFAULT '{}',

    -- Audit timestamp
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),

    -- Ensure unique chunks per email position
    CONSTRAINT uq_email_chunk_position UNIQUE(email_id, chunk_index)
);

-- ============================================================================
-- Indexes for email_chunks
-- ============================================================================

-- Foreign key lookup
CREATE INDEX IF NOT EXISTS idx_email_chunks_email_id
    ON email_chunks(email_id);

-- Deduplication lookups
CREATE INDEX IF NOT EXISTS idx_email_chunks_content_hash
    ON email_chunks(content_hash);
CREATE INDEX IF NOT EXISTS idx_email_chunks_quick_hash
    ON email_chunks(quick_hash);

-- Duplicate filtering (partial index for efficiency)
CREATE INDEX IF NOT EXISTS idx_email_chunks_is_duplicate
    ON email_chunks(is_duplicate)
    WHERE is_duplicate = FALSE;

-- Composite index for hash-based duplicate detection
CREATE INDEX IF NOT EXISTS idx_email_chunks_hash_duplicate
    ON email_chunks(content_hash, is_duplicate);

-- ============================================================================
-- HNSW Vector Index for Semantic Search
--
-- HNSW (Hierarchical Navigable Small World) is chosen over IVFFlat because:
--   - Better recall at similar query speeds
--   - No need to rebuild when data changes
--   - Works well for our dataset size (100K-1M chunks)
--
-- Parameters:
--   - m = 16: Number of connections per layer (default)
--   - ef_construction = 64: Size of dynamic candidate list for construction
--   - Using cosine distance (vector_cosine_ops) for semantic similarity
-- ============================================================================

CREATE INDEX IF NOT EXISTS idx_email_chunks_embedding_hnsw
    ON email_chunks
    USING hnsw (embedding vector_cosine_ops)
    WITH (m = 16, ef_construction = 64);

-- ============================================================================
-- Table: enhanced_email_embeddings
-- Context-enriched embeddings with sender history and classification
--
-- This table stores embeddings that incorporate additional context:
--   - Thread conversation history
--   - Sender interaction patterns
--   - Pipeline classification metadata
--   - Related article links
-- ============================================================================

CREATE TABLE IF NOT EXISTS enhanced_email_embeddings (
    id SERIAL PRIMARY KEY,

    -- Link to source email
    email_id INTEGER NOT NULL REFERENCES classified_emails(id) ON DELETE CASCADE,

    -- Embedding type for different use cases
    embedding_type VARCHAR(50) NOT NULL,  -- message, response, thread, context, comprehensive

    -- The enhanced embedding
    embedding VECTOR(384),

    -- Context metadata (denormalized for query efficiency)
    thread_id VARCHAR(255),
    sender_email VARCHAR(255),
    pipeline_classification VARCHAR(100),

    -- Sender intelligence
    sender_interaction_count INTEGER DEFAULT 0,
    thread_message_count INTEGER DEFAULT 0,

    -- Context inclusion flags
    includes_response BOOLEAN DEFAULT FALSE,
    includes_thread_context BOOLEAN DEFAULT FALSE,
    includes_sender_history BOOLEAN DEFAULT FALSE,
    includes_pipeline_context BOOLEAN DEFAULT FALSE,

    -- Related content
    related_article_count INTEGER DEFAULT 0,

    -- Extracted metadata
    search_keywords JSONB DEFAULT '[]',
    business_context JSONB DEFAULT '{}',
    context_summary TEXT,

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),

    -- One embedding per type per email
    CONSTRAINT uq_enhanced_embedding_type UNIQUE(email_id, embedding_type)
);

-- ============================================================================
-- Indexes for enhanced_email_embeddings
-- ============================================================================

CREATE INDEX IF NOT EXISTS idx_enhanced_embeddings_email
    ON enhanced_email_embeddings(email_id);
CREATE INDEX IF NOT EXISTS idx_enhanced_embeddings_type
    ON enhanced_email_embeddings(embedding_type);
CREATE INDEX IF NOT EXISTS idx_enhanced_embeddings_sender
    ON enhanced_email_embeddings(sender_email);
CREATE INDEX IF NOT EXISTS idx_enhanced_embeddings_classification
    ON enhanced_email_embeddings(pipeline_classification);

-- HNSW index for enhanced embeddings
CREATE INDEX IF NOT EXISTS idx_enhanced_embeddings_hnsw
    ON enhanced_email_embeddings
    USING hnsw (embedding vector_cosine_ops)
    WITH (m = 16, ef_construction = 64);

-- ============================================================================
-- Table: sender_interaction_history
-- Aggregated sender statistics for embedding enrichment
-- ============================================================================

CREATE TABLE IF NOT EXISTS sender_interaction_history (
    id SERIAL PRIMARY KEY,
    sender_email VARCHAR(255) UNIQUE NOT NULL,
    sender_name TEXT,

    -- Interaction counts
    total_emails_sent INTEGER DEFAULT 0,
    total_emails_responded INTEGER DEFAULT 0,
    total_emails_received INTEGER DEFAULT 0,

    -- Temporal data
    first_contact_date TIMESTAMP WITH TIME ZONE,
    last_contact_date TIMESTAMP WITH TIME ZONE,

    -- Computed metrics
    response_rate FLOAT,
    avg_response_time_hours FLOAT,

    -- Domain info
    primary_domain VARCHAR(255),

    -- Computed score
    interaction_score FLOAT,

    -- Audit
    created_at TIMESTAMP WITH TIME ZONE DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_sender_history_email
    ON sender_interaction_history(sender_email);
CREATE INDEX IF NOT EXISTS idx_sender_history_score
    ON sender_interaction_history(interaction_score DESC);

-- ============================================================================
-- Comments
-- ============================================================================

COMMENT ON TABLE email_chunks IS
'Semantic chunks of email content with 384-dimensional vector embeddings
from all-MiniLM-L6-v2. This is the primary table for RAG search operations.
Each email is typically split into 2-10 chunks based on content structure.';

COMMENT ON COLUMN email_chunks.embedding IS
'384-dimensional vector embedding from sentence-transformers/all-MiniLM-L6-v2.
Model chosen for CPU efficiency - runs well on MacBook without GPU.';

COMMENT ON TABLE enhanced_email_embeddings IS
'Context-enriched embeddings that incorporate sender history, thread context,
and classification metadata. Use for more sophisticated search queries.';

COMMIT;
