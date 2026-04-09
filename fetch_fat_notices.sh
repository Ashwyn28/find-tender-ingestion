#!/usr/bin/env bash
# fetch_fat_notices.sh
# Fetches planning and award notices from Find a Tender (2023 to present)
# then identifies planning notices with no corresponding contract award.

set -euo pipefail

BASE_URL="https://www.find-tender.service.gov.uk/api/1.0/ocdsReleasePackages"
UPDATED_FROM="2023-01-01T00:00:00"
UPDATED_TO="2024-12-17T23:59:59"
LIMIT=100
OUTPUT_DIR="./fat_output"

# ── Rate limiting ─────────────────────────────
DELAY_BETWEEN_PAGES=2          # seconds between each page request
RETRY_DELAY=30                 # seconds to wait after a 429
MAX_RETRIES=5                  # max retries per page before giving up
# ─────────────────────────────────────────────

mkdir -p "$OUTPUT_DIR"

PLANNING_FILE="$OUTPUT_DIR/planning_releases.json"
AWARD_FILE="$OUTPUT_DIR/award_releases.json"
GAP_FILE="$OUTPUT_DIR/no_award_ocids.json"
SUMMARY_FILE="$OUTPUT_DIR/summary.txt"

echo "[]" > "$PLANNING_FILE"
echo "[]" > "$AWARD_FILE"

# ─────────────────────────────────────────────
# Helper: fetch a single URL with retry + 429 backoff
# Sets global FETCH_RESPONSE on success, exits on failure
# ─────────────────────────────────────────────
fetch_with_retry() {
  local url="$1"
  local attempt=1

  while [[ $attempt -le $MAX_RETRIES ]]; do
    local http_code
    local body

    body=$(curl -s -w "\n%{http_code}" -H "Accept: application/json" "$url")
    http_code=$(echo "$body" | tail -n1)
    body=$(echo "$body" | sed '$d')

    if [[ "$http_code" == "200" ]]; then
      FETCH_RESPONSE="$body"
      return 0
    elif [[ "$http_code" == "429" ]]; then
      echo "  [429 Rate limited] Waiting ${RETRY_DELAY}s before retry (attempt $attempt/$MAX_RETRIES)..."
      sleep "$RETRY_DELAY"
    elif [[ "$http_code" == "503" || "$http_code" == "502" ]]; then
      echo "  [${http_code} Server error] Waiting ${RETRY_DELAY}s before retry (attempt $attempt/$MAX_RETRIES)..."
      sleep "$RETRY_DELAY"
    else
      echo "  ERROR: HTTP $http_code on attempt $attempt — $url" >&2
      attempt=$((attempt + 1))
      sleep 5
      continue
    fi

    attempt=$((attempt + 1))
  done

  echo "  FATAL: Max retries reached for $url" >&2
  exit 1
}

# ─────────────────────────────────────────────
# Helper: paginate through all results for a stage
# Usage: fetch_stage <stage> <output_file>
# ─────────────────────────────────────────────
fetch_stage() {
  local stage="$1"
  local out_file="$2"
  local cursor=""
  local page=1
  local total=0
  local tmp_all="$OUTPUT_DIR/tmp_${stage}_all.json"

  echo "[]" > "$tmp_all"

  echo ""
  echo "=== Fetching stage: $stage ==="

  local url="${BASE_URL}?stages=${stage}&updatedFrom=${UPDATED_FROM}&updatedTo=${UPDATED_TO}&limit=${LIMIT}"

  while true; do
    echo "  Page $page — fetching..."
    fetch_with_retry "$url"

    local page_releases
    page_releases=$(echo "$FETCH_RESPONSE" | jq '.releases // []')

    local count
    count=$(echo "$page_releases" | jq 'length')
    total=$((total + count))
    echo "  Got $count releases (running total: $total)"

    # Merge into accumulator using files to avoid arg length limits
    local tmp_page="$OUTPUT_DIR/tmp_${stage}_page.json"
    echo "$page_releases" > "$tmp_page"
    jq -n --slurpfile acc "$tmp_all" --slurpfile new "$tmp_page" '$acc[0] + $new[0]' > "$OUTPUT_DIR/tmp_${stage}_merged.json"
    mv "$OUTPUT_DIR/tmp_${stage}_merged.json" "$tmp_all"
    rm -f "$tmp_page"

    # Check for next page URL in .links.next
    local next_url
    next_url=$(echo "$FETCH_RESPONSE" | jq -r '.links.next // empty')

    if [[ -z "$next_url" ]]; then
      echo "  No more pages for stage=$stage"
      break
    fi

    url="$next_url"
    page=$((page + 1))

    echo "  Waiting ${DELAY_BETWEEN_PAGES}s before next page..."
    sleep "$DELAY_BETWEEN_PAGES"
  done

  cp "$tmp_all" "$out_file"
  rm -f "$tmp_all"
  echo "  Saved $total releases to $out_file"
}

# ─────────────────────────────────────────────
# Fetch both stages
# ─────────────────────────────────────────────
fetch_stage "planning" "$PLANNING_FILE"

# Pause between stages
echo ""
echo "Pausing 5s between stages..."
sleep 5

fetch_stage "award" "$AWARD_FILE"

# ─────────────────────────────────────────────
# Gap analysis: planning OCIDs with no award
# ─────────────────────────────────────────────
echo ""
echo "=== Running gap analysis ==="

jq -n \
  --slurpfile planning "$PLANNING_FILE" \
  --slurpfile award "$AWARD_FILE" \
  '
  ($planning[0] | map(.ocid)) as $planning_ocids |
  ($award[0]    | map(.ocid)) as $award_ocids |
  ($planning_ocids | map(select(. as $o | $award_ocids | index($o) | not)))
  ' > "$GAP_FILE"

PLANNING_COUNT=$(jq 'length' "$PLANNING_FILE")
AWARD_COUNT=$(jq 'length' "$AWARD_FILE")
GAP_COUNT=$(jq 'length' "$GAP_FILE")

{
  echo "Find a Tender — Pipeline vs Award Gap Report"
  echo "Date range : $UPDATED_FROM  →  $UPDATED_TO"
  echo "Generated  : $(date)"
  echo ""
  echo "Planning notices fetched : $PLANNING_COUNT"
  echo "Award notices fetched    : $AWARD_COUNT"
  echo "Planning with NO award   : $GAP_COUNT"
  echo ""
  echo "OCIDs in gap saved to    : $GAP_FILE"
} | tee "$SUMMARY_FILE"

echo ""
echo "Done. Output files:"
echo "  $PLANNING_FILE"
echo "  $AWARD_FILE"
echo "  $GAP_FILE"
echo "  $SUMMARY_FILE"
