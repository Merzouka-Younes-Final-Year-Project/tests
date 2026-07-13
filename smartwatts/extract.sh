#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# extract.sh — Extract SmartWatts CSV data into per-experiment JSONs
#
# Reads SmartWatts PowerReport.csv files (from smartwatts/data/) and
# timestamps.csv (from CWD/data/), then produces per-experiment JSON files
# compatible with plot.py and report_*.py in CWD/extracted/{host,rapl,consumer}/.
#
# Usage:
#   ./smartwatts/extract.sh
#
# Expects:
#   - $SCRIPT_DIR/data/sensor-global/PowerReport.csv
#   - $SCRIPT_DIR/data/sensor-rapl/PowerReport.csv
#   - $SCRIPT_DIR/data/sensor-/stress.slice/stress-ng.slice/*/PowerReport.csv
#   - ./data/timestamps.csv
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

SMARTWATTS_DATA_DIR="$SCRIPT_DIR/data"
TIMESTAMPS_CSV="./data/timestamps.csv"
OUTPUT_DIR="./extracted"

# ── Helpers ──────────────────────────────────────────────────────────────────

_rows_to_json() {
    local tmp
    tmp=$(mktemp)
    cat > "$tmp"
    if [[ -s "$tmp" ]]; then
        echo -n "["
        local first=1
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            [[ $first -eq 0 ]] && echo -n ","
            echo -n "$line"
            first=0
        done < "$tmp"
        echo "]"
    else
        echo "[]"
    fi
    rm -f "$tmp"
}

_extract() {
    local csv=$1 label=$2 field=$3
    [[ -f "$csv" ]] || { echo "  $label CSV not found, skipping"; return; }

    for i in "${!_start_ts[@]}"; do
        local exp_num=$(( i + 1 ))
        local cur=${_start_ts[$i]}
        local nxt
        if (( i + 1 < num_exp )); then
            nxt=${_start_ts[$(( i + 1 ))]}
        else
            nxt=9999999999
        fi
        local cur_ms=$(( cur * 1000 ))
        local nxt_ms=$(( nxt * 1000 ))

        mkdir -p "$OUTPUT_DIR/$label"

        awk -F, -v sm="$cur_ms" -v em="$nxt_ms" -v fld="$field" '
        NR == 1 {
            for (i = 1; i <= NF; i++) {
                if ($i == "timestamp") tsc = i
                if ($i == "power") valc = i
            }
            next
        }
        {
            ts = $tsc + 0
            if (ts >= sm && ts < em)
                printf "{\"timestamp\": %d, \"%s\": %s}\n", ts / 1000, fld, $valc
        }' "$csv" | _rows_to_json > "$OUTPUT_DIR/$label/$exp_num.json"

        local nrec
        nrec=$(awk -F, -v sm="$cur_ms" -v em="$nxt_ms" '
        NR > 1 { ts = $1 + 0; if (ts >= sm && ts < em) c++ } END { print c+0 }
        ' "$csv")
        echo "    → $label/$exp_num.json  (${nrec} records)"
    done
}

# ── Main ─────────────────────────────────────────────────────────────────────

echo "=== SmartWatts Data Extraction ==="

[[ -f "$TIMESTAMPS_CSV" ]] || { echo "ERROR: $TIMESTAMPS_CSV not found"; exit 1; }
[[ -d "$SMARTWATTS_DATA_DIR" ]] || { echo "ERROR: $SMARTWATTS_DATA_DIR not found"; exit 1; }

# Read experiment start timestamps
_start_ts=()
while IFS= read -r ts; do
    [[ -n "$ts" ]] && _start_ts+=("$ts")
done < <(awk -F, 'NR>1 {print $1}' "$TIMESTAMPS_CSV")
num_exp=${#_start_ts[@]}
echo "Found $num_exp experiment(s)"

# Archive old extracted data
if ls "$OUTPUT_DIR"/*/*.json 2>/dev/null | head -1 &>/dev/null; then
    ts=$(date +%Y%m%d_%H%M%S)
    mkdir -p "$OUTPUT_DIR/old/$ts"
    for d in host rapl consumer; do
        [[ -d "$OUTPUT_DIR/$d" ]] && mv "$OUTPUT_DIR/$d"/*.json "$OUTPUT_DIR/old/$ts/" 2>/dev/null || true
    done
    echo "Archived old data → $OUTPUT_DIR/old/$ts/"
fi

mkdir -p "$OUTPUT_DIR"/{host,rapl,consumer}

# ── Locate SmartWatts CSV files ──────────────────────────────────────────────

# Global and RAPL are single well-known paths
GLOBAL_CSV="$SMARTWATTS_DATA_DIR/sensor-global/PowerReport.csv"
RAPL_CSV="$SMARTWATTS_DATA_DIR/sensor-rapl/PowerReport.csv"

# Stress-ng: multiple cgroup scope dirs can accumulate (e.g. docker-<hash>.scope).
# Collect ALL matching files and concatenate them so no data is missed.
STRESS_CSV_FILES=()
while IFS= read -r -d '' f; do
    STRESS_CSV_FILES+=("$f")
done < <(find "$SMARTWATTS_DATA_DIR" -path "*/stress.slice/stress-ng.slice/*/PowerReport.csv" -print0 2>/dev/null)

STRESS_CSV=""
if [[ ${#STRESS_CSV_FILES[@]} -gt 0 ]]; then
    STRESS_CSV=$(mktemp)
    # Header from the first file only
    head -n 1 "${STRESS_CSV_FILES[0]}" > "$STRESS_CSV"
    # Data rows from all files (skip their individual headers)
    for f in "${STRESS_CSV_FILES[@]}"; do
        tail -n +2 "$f" >> "$STRESS_CSV"
    done
    trap "rm -f '$STRESS_CSV'" EXIT
    echo "  Stress: ${#STRESS_CSV_FILES[@]} file(s) concatenated"
else
    echo "  Stress: not found"
fi

echo "  Global: ${GLOBAL_CSV:-(not found)}"
echo "  RAPL:   ${RAPL_CSV:-(not found)}"

_extract "$GLOBAL_CSV" "host" "consumption"
_extract "$RAPL_CSV" "rapl" "power_w"
[[ -n "$STRESS_CSV" ]] && _extract "$STRESS_CSV" "consumer" "consumption"

echo "Done. Extracted data in $OUTPUT_DIR/"
