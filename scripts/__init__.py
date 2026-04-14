"""
Email Ingestion Data Warehouse - Processing Scripts

This package provides the core email processing pipeline:
  - gmail_extractor: Gmail API extraction with deduplication
  - email_normalization: Content normalization for fingerprinting
  - email_deduplication: Advanced fingerprinting with alias resolution
  - batch_chunking: Semantic chunking with embeddings
  - batch_classifier: LLM-based classification
  - participant_extractor: Sender/recipient extraction

Originally developed for Bushwick Daily's AI-powered newsroom.
"""

__version__ = "1.0.0"
