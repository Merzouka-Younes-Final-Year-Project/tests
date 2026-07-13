#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# cleanup.sh — Remove all SmartWatts CSV output data
#
# Deletes the entire smartwatts/data/ directory so the next experiment starts
# with a clean slate. Call before docker compose up.
# ─────────────────────────────────────────────────────────────────────────────

SMARTWATTS_DATA_DIR="$(cd "$(dirname "$0")" && pwd)/data"

if [[ -d "$SMARTWATTS_DATA_DIR" ]]; then
    rm -rf "$SMARTWATTS_DATA_DIR"
    echo "Cleaned $SMARTWATTS_DATA_DIR"
else
    echo "Nothing to clean (no data directory)"
fi
