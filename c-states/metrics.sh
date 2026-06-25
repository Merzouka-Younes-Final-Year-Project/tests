#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    echo "Usage: $0 [metric]"
    echo "  metric  mape      Mean Absolute Percentage Error (default)"
    echo "          diff      Signed difference: after_mean - before_mean"
    echo "          welch     Welch's t-test t-stat and p-value"
    echo "          overhead  Scaphandre overhead as % of host total"
    echo "          all       Report MAPE, diff, Welch's t-test, and overhead"
    exit 0
fi

METRIC="${1:-mape}"

for v in versions/*/; do
    v="${v%/}"
    [[ -f "$v/timestamps.csv" ]] || continue
    echo "=== $v ==="

    if [[ "$METRIC" != "overhead" ]]; then
        if [[ -d "$v/consumer" ]]; then
            echo "-- Error metrics (consumer) --"
            python3 ../scripts/report_error.py --data-dir "$v" --input-dir "$v/consumer" \
                --metric "$([ "$METRIC" = "all" ] && echo "all" || echo "$METRIC")"
        fi
    fi

    if [[ "$METRIC" == "overhead" || "$METRIC" == "all" ]]; then
        if [[ -d "$v/overhead" ]]; then
            echo "-- Overhead --"
            python3 ../scripts/report_overhead.py --input-dir "$v/overhead"
        fi
    fi

    echo
done
