#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# extract-error.sh — Post-hoc error validation on saved chaos runs
#
# Runs on already-saved data (not part of the live measurement). For each
# validation_busy phase recorded in the chaos manifest, computes the RAPL
# baseline from the preceding validation_idle phase, joins the formula's
# per-target PowerReports (formula-output) and reports the usual attribution
# metrics (MAPE, WAPE) plus plots for three comparisons:
#
#   attribution  consumer sum vs RAPL workload delta (validation phases)
#   containers   sum of all container scopes vs raw RAPL (whole run)
#   host         host-level estimate vs raw RAPL (whole run)
#
# For the whole-run comparisons, idle-capable formula variants (those emitting
# a sensor-idle report) have their idle power added back to the container/host
# sums so the comparison is against raw RAPL; variants without sensor-idle
# (v1, per_cpu_inference) are compared directly.
#
# Usage:
#   ./smartwatts/validation/chaos/extract-error.sh <run-dir> [options]
#
# Options:
#   --replay            Run the formula container against <run-dir>/sensor-csv
#                       first, writing PowerReports to <run-dir>/formula-output
#                       (the CSV puller is non-streaming: capture, then replay).
#   --output-folder <d> Read formula-output from <d> instead of
#                       <run-dir>/formula-output — allows scoring different
#                       SmartWatts versions against the same recorded run.
#   --results-dir <d>   Write metrics/plots to <d> (default: <run-dir>/results).
#                       Use the scenario experiment/results dir when run from
#                       chaos.sh result.
#
# <run-dir> is a chaos data directory (e.g. validation/chaos/experiment/data or
# an archived copy) containing sensor-csv/, manifest.csv and formula-output/.
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCENARIO_DIR="$SCRIPT_DIR/validation/chaos"

source "$TOP_DIR/common.sh"
source "$TOP_DIR/.env" 2>/dev/null || true

PYTHON="$TOP_DIR/venv/bin/python"
[[ -x "$PYTHON" ]] || PYTHON=python3

usage() {
    echo "Usage: $0 <run-dir> [--output-folder <dir>] [--results-dir <dir>] [--replay]"
    exit 1
}

# ─── CLI ──────────────────────────────────────────────────────────────────────

RUN_DIR="${1:-}"
[[ -n "$RUN_DIR" ]] || usage
RUN_DIR=$(cd "$RUN_DIR" && pwd)
shift

OUTPUT_FOLDER=""
RESULTS_DIR=""
REPLAY=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --output-folder)
            [[ $# -ge 2 ]] || usage
            OUTPUT_FOLDER=$(cd "$2" && pwd)
            shift 2
            ;;
        --results-dir)
            [[ $# -ge 2 ]] || usage
            RESULTS_DIR=$(mkdir -p "$2" && cd "$2" && pwd)
            shift 2
            ;;
        --replay)
            REPLAY=1
            shift
            ;;
        *)
            echo "Unknown option: $1"
            usage
            ;;
    esac
done

[[ -d "$RUN_DIR/sensor-csv" ]] || { echo "ERROR: $RUN_DIR/sensor-csv not found"; exit 1; }
[[ -f "$RUN_DIR/manifest.csv" ]] || { echo "ERROR: $RUN_DIR/manifest.csv not found"; exit 1; }

FORMULA_OUTPUT="${OUTPUT_FOLDER:-$RUN_DIR/formula-output}"
RESULTS_DIR="${RESULTS_DIR:-$RUN_DIR/results}"

# ─── Formula replay (optional) ────────────────────────────────────────────────

if (( REPLAY )); then
    CHAOS_FORMULA_IMAGE="powerapi/smartwatts-formula"
    [[ -f "$RUN_DIR/config_smartwatts_csv.json" ]] || {
        echo "ERROR: $RUN_DIR/config_smartwatts_csv.json not found (needed for replay)"
        exit 1
    }
    echo "=== Formula replay (${CHAOS_FORMULA_IMAGE}) ==="
    mkdir -p "$FORMULA_OUTPUT"
    chmod 777 "$FORMULA_OUTPUT"
    rm -rf "$FORMULA_OUTPUT"/*

    # Bound the replay so it always ends. A complete replay takes roughly the
    # input span (the formula paces over captured samples); add a generous
    # margin so slow model-fitting never truncates valid data.
    local span_s=0 csv csv_first csv_last
    for csv in rapl.csv msr.csv core.csv; do
        [[ -f "$RUN_DIR/sensor-csv/$csv" ]] || continue
        csv_first=$(awk -F, 'NR>1 && $1+0>0 {print $1; exit}' "$RUN_DIR/sensor-csv/$csv")
        csv_last=$(awk -F, 'NR>1 {last=$1} END {print last}' "$RUN_DIR/sensor-csv/$csv")
        if [[ -n "$csv_first" && -n "$csv_last" ]]; then
            span_s=$(( (csv_last - csv_first) / 1000 ))
            break
        fi
    done
    [[ "$span_s" -gt 0 ]] || span_s=3600

    local timeout_s=$(( span_s * 12 / 10 + 300 ))
    echo "  Input span: ${span_s}s → replay timeout: ${timeout_s}s"

    if ! timeout --preserve-status "$timeout_s" docker run --rm --network host \
        -v "$RUN_DIR/config_smartwatts_csv.json:/config_smartwatts_csv.json:ro" \
        -v "$RUN_DIR/sensor-csv:/data/input:ro" \
        -v "$FORMULA_OUTPUT:/data/output" \
        "$CHAOS_FORMULA_IMAGE" --config-file /config_smartwatts_csv.json; then
        echo "WARNING: formula replay did not finish within ${timeout_s}s (bounded)."
        echo "  The output below may be incomplete; check the newest PowerReport timestamp."
    fi

    # Completion check: the newest inferred report should cover (at least
    # approximately) the newest captured sensor sample.
    local newest_report newest_output
    newest_report=$(find "$FORMULA_OUTPUT" -name PowerReport.csv -type f 2>/dev/null \
        -exec awk -F, 'NR>1 {last=$1} END {print last+0, FILENAME}' {} + \
        | sort -n | tail -1)
    newest_output=$(echo "$newest_report" | awk '{print $1}')
    if [[ -n "$newest_output" && -n "$csv_last" && "$newest_output" -lt "$csv_last" ]]; then
        echo "WARNING: inferred data is incomplete: newest report ts $newest_output ms < newest input ts $csv_last ms."
    fi

    echo "  Replay done -> $FORMULA_OUTPUT"
fi

[[ -d "$FORMULA_OUTPUT" ]] || {
    echo "ERROR: formula-output not found at $FORMULA_OUTPUT"
    echo "  Run with --replay, or pass --output-folder <dir> with the formula output."
    exit 1
}

# ─── Window extraction ────────────────────────────────────────────────────────

echo "=== Extracting validation windows ==="
"$PYTHON" "$SCENARIO_DIR/extract_error.py" \
    "$RUN_DIR" \
    --formula-output "$FORMULA_OUTPUT" \
    --output "$RUN_DIR/validation"

# ─── Metrics ──────────────────────────────────────────────────────────────────

echo "=== Computing attribution metrics ==="
mkdir -p "$RESULTS_DIR"
{
    echo "=== Attribution MAPE (consumer_consumption vs RAPL workload delta, validation phases, via report_error.py) ==="
    "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
        --data-dir "$RUN_DIR" \
        --input-dir "$RUN_DIR/validation" \
        --field consumer_consumption \
        --reference consumption \
        --metric mape || true
    echo ""
    echo "=== Attribution WAPE (via report_error.py) ==="
    "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
        --data-dir "$RUN_DIR" \
        --input-dir "$RUN_DIR/validation" \
        --field consumer_consumption \
        --reference consumption \
        --metric wape || true
    echo ""
    echo "=== Containers MAPE (sum of all container scopes vs raw RAPL, whole run, via report_error.py) ==="
    "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
        --data-dir "$RUN_DIR" \
        --input-dir "$RUN_DIR/validation/containers" \
        --field consumer_consumption \
        --reference consumption \
        --metric mape || true
    echo ""
    echo "=== Containers WAPE (sum of all container scopes vs raw RAPL, whole run, via report_error.py) ==="
    "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
        --data-dir "$RUN_DIR" \
        --input-dir "$RUN_DIR/validation/containers" \
        --field consumer_consumption \
        --reference consumption \
        --metric wape || true
    echo ""
    echo "=== Host MAPE (host-level estimate vs raw RAPL, whole run, via report_error.py) ==="
    "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
        --data-dir "$RUN_DIR" \
        --input-dir "$RUN_DIR/validation/host" \
        --field general_consumption \
        --reference consumption \
        --metric mape || true
    echo ""
    echo "=== Host WAPE (host-level estimate vs raw RAPL, whole run, via report_error.py) ==="
    "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
        --data-dir "$RUN_DIR" \
        --input-dir "$RUN_DIR/validation/host" \
        --field general_consumption \
        --reference consumption \
        --metric wape || true
} > "$RESULTS_DIR/metrics"
echo "  → Metrics saved to $RESULTS_DIR/metrics"

# ─── Plot ─────────────────────────────────────────────────────────────────────

if ls "$RUN_DIR/validation"/*.json &>/dev/null; then
    echo "=== Plotting attribution (consumer vs RAPL workload delta) ==="
    "$PYTHON" "$TOP_DIR/scripts/plot.py" \
        --data-dir "$RUN_DIR" \
        --input-dir "$RUN_DIR/validation" \
        --metrics consumption \
        --y-label "Power (W)" \
        --output "$RESULTS_DIR/consumption_attribution.png" || true
    echo "  → Plot saved to $RESULTS_DIR/consumption_attribution.png"
fi

if ls "$RUN_DIR/validation/containers"/*.json &>/dev/null; then
    echo "=== Plotting containers vs RAPL ==="
    "$PYTHON" "$TOP_DIR/scripts/plot.py" \
        --data-dir "$RUN_DIR" \
        --input-dir "$RUN_DIR/validation/containers" \
        --metrics consumer_consumption,consumption \
        --y-label "Power (W)" \
        --output "$RESULTS_DIR/consumption_containers.png" || true
    echo "  → Plot saved to $RESULTS_DIR/consumption_containers.png"
fi

if ls "$RUN_DIR/validation/host"/*.json &>/dev/null; then
    echo "=== Plotting host estimate vs RAPL ==="
    "$PYTHON" "$TOP_DIR/scripts/plot.py" \
        --data-dir "$RUN_DIR" \
        --input-dir "$RUN_DIR/validation/host" \
        --metrics general_consumption,consumption \
        --y-label "Power (W)" \
        --output "$RESULTS_DIR/consumption_host.png" || true
    echo "  → Plot saved to $RESULTS_DIR/consumption_host.png"
fi

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] || \
    { OWNER_USER="$(id -un)"; OWNER_GROUP="$(id -gn)"; }
for _chown_dir in "$RUN_DIR" "$RESULTS_DIR" "${OUTPUT_FOLDER:-}" "$FORMULA_OUTPUT"; do
    [[ -n "$_chown_dir" && -e "$_chown_dir" ]] && \
        chown -R "${OWNER_USER}:${OWNER_GROUP}" "$_chown_dir" 2>/dev/null || true
done

echo ""
echo "Done."
echo "  Metrics: $RESULTS_DIR/metrics"
echo "  Windows: $RUN_DIR/validation/"
