#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# formula.sh — Evaluate SmartWatts formula variants
#
# Usage:
#   ./smartwatts/formula.sh <N>          Run N experiments per tag
#   ./smartwatts/formula.sh plot [ARGS]  Re-generate plots only
#
# Required .env variables (in addition to those required by common.sh):
#   SYSTEM         — hardware identifier, used in output paths
#   WORKLOAD_CPU   — core index of stressor
#   IDLE_CPUS      — idle CPU list
#   IRQ_CPU        — IRQ sink CPU
#
# The TAGS array below can be extended with different SmartWatts config
# variants. For each tag, a full experiment is run and results are saved
# under smartwatts/formula/data/${SYSTEM}/${tag}/.
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$TOP_DIR/common.sh"

TAGS=(
    smartwatts
)

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="$TOP_DIR/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found in $TOP_DIR"; exit 1; }
    source "$env_file"
    for var in SYSTEM WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done
    STRESS_DURATION=$(( OBSERVATION * 3 ))
    _parse_idle_cpus
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    local per_tag=$(( WARMUP_DURATION + n * (PRE_STRESS + STRESS_DURATION + PRE_STRESS) ))
    echo $(( num_tags * per_tag / 60 ))
}

# ─── SmartWatts lifecycle ────────────────────────────────────────────────────

_start_smartwatts() {
    echo "Starting SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" up -d
    sleep 20
}

_stop_smartwatts() {
    echo "Stopping SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" down || true
}

_clean_smartwatts_data() {
    "$SCRIPT_DIR/cleanup.sh"
}

# ─── Experiment runner ────────────────────────────────────────────────────────

_run_smartwatts_test() {
    local n=$1
    "$SCRIPT_DIR/test.sh" "$n"
}

# ─── Plotting ─────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="$SCRIPT_DIR/formula/data/${SYSTEM}/${tag}"
    [[ -d "$data_dir/extracted" ]] || { echo "  No extracted data for $tag, skipping plots."; return; }
    local extracted="$data_dir/extracted"

    echo "  Plotting $tag..."

    for metric_dir in host consumer; do
        [[ -d "$extracted/$metric_dir" ]] || continue
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/$metric_dir" \
            --metrics consumption \
            --y-label "Power (W)" \
            --output "$extracted/consumption_${metric_dir}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    
    if [[ -d "$extracted/rapl" ]]; then
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/rapl" \
            --metrics power_w \
            --y-label "Power (W)" \
            --output "$extracted/consumption_rapl.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
}

_curate_graphs() {
    local tag=$1
    local src="$SCRIPT_DIR/formula/data/${SYSTEM}/${tag}"
    local dst="$SCRIPT_DIR/formula/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_consumer.png consumption_rapl.png; do
        [[ -f "$src/extracted/$f" ]] && cp "$src/extracted/$f" "$dst/$f"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="$SCRIPT_DIR/formula/data/${SYSTEM}/${tag}"
    local extracted="$data_dir/extracted"
    local metrics_file="$SCRIPT_DIR/formula/results/${SYSTEM}/${tag}/metrics"
    [[ -d "$extracted/consumer" ]] || return 0
    mkdir -p "$SCRIPT_DIR/formula/results/${SYSTEM}/${tag}"

    echo "  Computing per-experiment statistics..."
    {
        echo "=== Consumer Statistics ==="
        for f in "$extracted/consumer"/*.json; do
            [[ -f "$f" ]] || continue
            exp=$(basename "$f" .json)
            n=$(jq 'length' "$f" 2>/dev/null || echo 0)
            mean=$(jq '[.[].consumption] | if length > 0 then add / length else 0 end' "$f" 2>/dev/null || echo 0)
            echo "  Experiment $exp: $n records, mean=${mean} W"
        done
        echo ""
        echo "=== Host Statistics ==="
        for f in "$extracted/host"/*.json; do
            [[ -f "$f" ]] || continue
            exp=$(basename "$f" .json)
            n=$(jq 'length' "$f" 2>/dev/null || echo 0)
            mean=$(jq '[.[].consumption] | if length > 0 then add / length else 0 end' "$f" 2>/dev/null || echo 0)
            echo "  Experiment $exp: $n records, mean=${mean} W"
        done
    } > "$metrics_file" 2>&1 || true
    echo "  → Metrics saved to $metrics_file"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    for tag in "${TAGS[@]}"; do
        _run_tag_plots "$tag" "$@"
        _curate_graphs "$tag"
        _report_metrics "$tag"
    done
    exit 0
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 <N>  or  $0 plot [plot-args]"
    exit 1
fi

echo "Archiving existing data and results..."
_archive_all_existing "$SCRIPT_DIR/formula"

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  SmartWatts Formula Evaluation — ${N} experiment(s) per tag, ${#TAGS[@]} tag(s)"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}"
echo "  Timings: PRE_STRESS=${PRE_STRESS}s  OBSERVATION=${OBSERVATION}s  STRESS_DURATION=${STRESS_DURATION}s  WARMUP=${WARMUP_DURATION}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

for tag in "${TAGS[@]}"; do
    echo "════════════════════════════════════════════════════"
    echo "  TAG: $tag"
    echo "════════════════════════════════════════════════════"

    sudo -v
    _run_smartwatts_test "$N"

    local_data="$SCRIPT_DIR/formula/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"
    if [[ -d ./extracted ]]; then
        cp -r ./extracted "$local_data/extracted"
        rm -rf ./extracted
    fi

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in $SCRIPT_DIR/formula/results/${SYSTEM}/${tag}/"
done

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" "$SCRIPT_DIR/formula/"

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./smartwatts/formula.sh plot [extra-args]"
