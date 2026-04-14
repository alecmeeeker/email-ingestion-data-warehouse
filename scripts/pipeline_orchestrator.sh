#!/bin/bash
#
# Email Ingestion Pipeline Orchestrator
#
# This script runs the complete email ingestion pipeline:
# 1. Extract emails from Gmail using service account
# 2. Create chunks and embeddings for RAG search
# 3. Classify emails using LLM (Gemini Flash)
# 4. Extract email participants for intelligence system
#
# Usage:
#   ./pipeline_orchestrator.sh                        # Full pipeline
#   ./pipeline_orchestrator.sh --skip-classification  # Skip LLM step
#   ./pipeline_orchestrator.sh --max-emails 100       # Limit extraction
#
# Environment:
#   Requires .env file with GOOGLE_SERVICE_ACCOUNT_FILE, GMAIL_DELEGATE_EMAIL, etc.
#
# Originally developed for Bushwick Daily's AI-powered newsroom.

set -e  # Exit on error

# Color codes for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Default settings
SKIP_CLASSIFICATION=false
MAX_EMAILS=500
BATCH_SIZE=50

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --skip-classification)
            SKIP_CLASSIFICATION=true
            shift
            ;;
        --max-emails)
            MAX_EMAILS="$2"
            shift 2
            ;;
        --batch-size)
            BATCH_SIZE="$2"
            shift 2
            ;;
        *)
            echo "Unknown option: $1"
            echo "Usage: $0 [--skip-classification] [--max-emails N] [--batch-size N]"
            exit 1
            ;;
    esac
done

# Activate virtual environment if it exists
if [ -d "venv" ]; then
    echo -e "${BLUE}Activating virtual environment...${NC}"
    source venv/bin/activate
fi

# Load environment variables from .env file
if [ -f ".env" ]; then
    echo -e "${BLUE}Loading environment variables from .env...${NC}"
    export $(grep -v '^#' .env | xargs)
fi

# Validate required environment variables
check_env() {
    if [ -z "${!1}" ]; then
        echo -e "${RED}ERROR: $1 environment variable is not set${NC}"
        echo "Please configure it in your .env file"
        exit 1
    fi
}

echo -e "${GREEN}========================================${NC}"
echo -e "${GREEN}Email Ingestion Pipeline${NC}"
echo -e "${GREEN}========================================${NC}"

# Check required vars
check_env "GOOGLE_SERVICE_ACCOUNT_FILE"
check_env "GMAIL_DELEGATE_EMAIL"
check_env "DB_NAME"

# Check database connectivity
echo -e "\n${YELLOW}Checking database connectivity...${NC}"
if ! psql -d "${DB_NAME}" -c "SELECT 1" > /dev/null 2>&1; then
    echo -e "${RED}ERROR: Cannot connect to database ${DB_NAME}${NC}"
    echo "Make sure PostgreSQL is running and the database exists"
    exit 1
fi
echo -e "${GREEN}Database connection OK${NC}"

# Step 1: Extract emails from Gmail
echo -e "\n${YELLOW}Step 1: Extracting emails from Gmail...${NC}"
python scripts/gmail_extractor.py --max-results "$MAX_EMAILS"

if [ $? -ne 0 ]; then
    echo -e "${RED}ERROR: Gmail extraction failed!${NC}"
    exit 1
fi
echo -e "${GREEN}Gmail extraction completed!${NC}"

# Step 2: Create chunks and embeddings
echo -e "\n${YELLOW}Step 2: Creating chunks and embeddings...${NC}"
python scripts/batch_chunking.py

if [ $? -ne 0 ]; then
    echo -e "${RED}ERROR: Chunking and embedding failed!${NC}"
    exit 1
fi
echo -e "${GREEN}Chunking completed!${NC}"

# Step 3: Classify emails (optional)
if [ "$SKIP_CLASSIFICATION" = true ]; then
    echo -e "\n${YELLOW}Step 3: SKIPPED (--skip-classification)${NC}"
else
    echo -e "\n${YELLOW}Step 3: Classifying emails...${NC}"

    if [ -z "$GEMINI_API_KEY" ]; then
        echo -e "${YELLOW}Warning: GEMINI_API_KEY not set, skipping classification${NC}"
    else
        python scripts/batch_classifier.py --all --batch-size "$BATCH_SIZE"

        if [ $? -ne 0 ]; then
            echo -e "${YELLOW}Warning: Classification had issues${NC}"
            # Non-fatal - continue pipeline
        else
            echo -e "${GREEN}Classification completed!${NC}"
        fi
    fi
fi

# Step 4: Extract participants
echo -e "\n${YELLOW}Step 4: Extracting email participants...${NC}"
python scripts/participant_extractor.py --incremental

if [ $? -ne 0 ]; then
    echo -e "${RED}ERROR: Participant extraction failed!${NC}"
    exit 1
fi
echo -e "${GREEN}Participant extraction completed!${NC}"

# Summary
echo -e "\n${GREEN}========================================${NC}"
echo -e "${GREEN}Pipeline Complete!${NC}"
echo -e "${GREEN}========================================${NC}"

# Show stats
python -c "
import psycopg2
import os

conn = psycopg2.connect(
    dbname=os.getenv('DB_NAME', 'email_warehouse'),
    user=os.getenv('DB_USER', 'postgres'),
    host=os.getenv('DB_HOST', 'localhost')
)
cur = conn.cursor()

cur.execute('SELECT COUNT(*) FROM classified_emails')
emails = cur.fetchone()[0]

cur.execute('SELECT COUNT(DISTINCT email_id) FROM email_chunks')
chunked = cur.fetchone()[0]

cur.execute('SELECT COUNT(*) FROM email_participants')
participants = cur.fetchone()[0]

print(f'  Emails in database: {emails:,}')
print(f'  Emails with chunks: {chunked:,}')
print(f'  Participant records: {participants:,}')

conn.close()
" 2>/dev/null || echo "  (Stats unavailable)"

echo ""
