#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    echo "Usage: $0 [metric]"
    echo "  metric  mape  Mean Absolute Percentage Error (default)"
    echo "          diff  Signed difference: after_mean - before_mean (same unit as data)"
    echo "          all   Report MAPE, diff, and Welch's t-test p-value"
    exit 0
fi

METRIC="${1:-mape}"

for v in versions/*/; do
    v="${v%/}"
    [[ -f "$v/enabled" && -d "$v/consumer" ]] || continue
    echo "=== $v ==="
    python3 scripts/report_error.py --data-dir "$v" --input-dir "$v/consumer" --metric "$METRIC"
    echo
done
