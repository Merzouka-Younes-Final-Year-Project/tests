#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# overhead.sh — SmartWatts overhead measurement experiments
#
# Measures SmartWatts' overhead by comparing RAPL power consumption before
# and after the SmartWatts stack starts, under minimal-noise conditions.
# Non-essential cgroups are frozen to reduce system noise.
#
# Usage:
#   ./smartwatts/overhead.sh <N>          Run N experiments
#   ./smartwatts/overhead.sh plot [ARGS]  Re-generate plots only
#
# Required .env variables:
#   SYSTEM            — hardware identifier, used in output paths
#   WORKLOAD_CPU      — core index
#   IDLE_CPUS         — idle CPU list
#   IRQ_CPU           — IRQ sink CPU
#
# Optional .env variables:
#   PRE_SCAPHANDRE    — settle time before starting SmartWatts (default: 120)
#   POST_SCAPHANDRE   — settle time after starting SmartWatts (default: 120)
#   ESSENTIAL_CGROUPS — cgroups to exclude from freezing
#                       default: init.scope system.slice user.slice stress-ng.slice
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$TOP_DIR/common.sh"

# ── Overhead-specific defaults ───────────────────────────────────────────────
readonly ESSENTIAL_CGROUPS=(
    init.scope
    system.slice
    user.slice
    # stress-ng.slice must never be frozen: docker leaves it behind after each
    # run, and freezing it freezes every new stress-ng container at birth
    # (see _cleanup_stress_cgroup in common.sh).
    stress-ng.slice
)

readonly TAGS=(
    smartwatts
)

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="$TOP_DIR/.env"
    [[ -f "$env_file" ]] || {
        echo "ERROR: .env not found in $TOP_DIR."
        echo "  Copy .env.example to .env and configure for this system."
        exit 1
    }
    source "$env_file"

    for var in SYSTEM WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done

    _parse_idle_cpus
    _compute_masks
    _read_hw_freq "$WORKLOAD_CPU"

    PRE_SCAPHANDRE="${PRE_SCAPHANDRE:-120}"
    POST_SCAPHANDRE="${POST_SCAPHANDRE:-120}"
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    local per_experiment=$(( PRE_SCAPHANDRE + POST_SCAPHANDRE ))
    echo $(( num_tags * n * per_experiment / 60 ))
}

# ─── SmartWatts lifecycle ────────────────────────────────────────────────────

_start_smartwatts() {
    echo "Starting SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" up -d
    sleep 15
}

_stop_smartwatts() {
    echo "Stopping SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" down || true
}

_clean_smartwatts_data() {
    echo "Cleaning SmartWatts sensor data..."
    rm -rf ./data/sensor-* 2>/dev/null || true
}

# ── Cgroup noise reduction ────────────────────────────────────────────────────

_freeze_cgroups() {
    echo "Freezing non-essential cgroups..."
    for cg in /sys/fs/cgroup/*/cgroup.freeze; do
        local name
        name=$(basename "$(dirname "$cg")")
        for e in "${ESSENTIAL_CGROUPS[@]}"; do
            [[ "$name" == "$e" ]] && continue 2
        done
        echo 1 | tee "$cg" || true
    done
}

_thaw_cgroups() {
    echo "Thawing cgroups..."
    for cg in /sys/fs/cgroup/*/cgroup.freeze; do
        echo 0 | sudo tee "$cg" > /dev/null 2>&1 || true
    done
}

# ── Overhead-specific init ────────────────────────────────────────────────────

_init_dirs() {
    mkdir -p ./data
    chmod 777 ./data
    echo "start,enable,end" > ./data/timestamps.csv
    mkdir -p ./data/rapl
    rm -f ./data/rapl_raw.json ./data/rapl/*.json 2>/dev/null || true
}

# ── Experiment ─────────────────────────────────────────────────────────────────

_run_experiment() {
    local experiment_index=$1

    echo "=== Overhead Experiment ${experiment_index} ==="

    local TS_START
    TS_START=$(date +%s)

    echo "  [1] Settle before SmartWatts (${PRE_SCAPHANDRE}s)..."
    sleep "${PRE_SCAPHANDRE}"

    echo "  Starting SmartWatts stack..."
    _clean_smartwatts_data
    _start_smartwatts

    local TS_ENABLE
    TS_ENABLE=$(date +%s)

    echo "  [2] SmartWatts started, settle (${POST_SCAPHANDRE}s)..."
    sleep "${POST_SCAPHANDRE}"

    _stop_smartwatts

    local TS_END
    TS_END=$(date +%s)

    echo "${TS_START},${TS_ENABLE},${TS_END}" >> ./data/timestamps.csv
    echo "  Overhead Experiment ${experiment_index} done."
}

# ── Plotting ───────────────────────────────────────────────────────────────────

_rapl_plot() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="$SCRIPT_DIR/overhead/data/${SYSTEM}/${tag}"
    [[ -d "$data_dir/rapl" ]] || { echo "  No RAPL data for $tag, skipping plot."; return; }
    echo "  Plotting RAPL power for $tag..."
    "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/rapl" \
        --metrics power_w \
        --output "$data_dir/consumption_rapl.png" \
        --y-label "Power (W)" \
        "${extra_args[@]+"${extra_args[@]}"}"
}

_curate_rapl() {
    local tag=$1
    local src="$SCRIPT_DIR/overhead/data/${SYSTEM}/${tag}"
    local dst="$SCRIPT_DIR/overhead/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    [[ -f "$src/consumption_rapl.png" ]] && cp "$src/consumption_rapl.png" "$dst/"
}

_report_metrics() {
    local tag=$1
    local data_dir="$SCRIPT_DIR/overhead/data/${SYSTEM}/${tag}"
    local results_dir="$SCRIPT_DIR/overhead/results/${SYSTEM}/${tag}"
    [[ -d "$data_dir/rapl" ]] || return 0
    mkdir -p "$results_dir"

    echo "  Computing overhead metrics..."
    "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/report_overhead.py" \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/rapl" \
        --split-column enable \
        --before-column start \
        --after-column end \
        --field power_w \
        --metrics diff,relative > "$results_dir/metrics" 2>&1 || true
    echo "  → Metrics saved to $results_dir/metrics"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    for tag in "${TAGS[@]}"; do
        _rapl_plot "$tag" "$@"
        _report_metrics "$tag"
        _curate_rapl "$tag"
    done
    exit 0
fi

_main() {
    local N=${1:-1}
    if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
        echo "Usage: $0 <N>  or  $0 plot [plot-args]"
        exit 1
    fi

    echo "Archiving existing data and results..."
    _archive_all_existing "$SCRIPT_DIR/overhead"

    _check_governor
    _check_isolcpus

    local ESTIMATED=$(_estimate_minutes "$N")
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  Overhead Measurement (SmartWatts) — ${N} experiment(s), ${#TAGS[@]} tag(s)"
    printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
    echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}"
    echo "  Timings: PRE_SCAPHANDRE=${PRE_SCAPHANDRE}s  POST_SCAPHANDRE=${POST_SCAPHANDRE}s"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    sleep 3

    local tag i rapl_pid
    for tag in "${TAGS[@]}"; do
        echo "════════════════════════════════════════════════════"
        echo "  TAG: $tag"
        echo "════════════════════════════════════════════════════"

        sudo -v
        _cleanup_stress_cgroup
        _reduce_noise
        _freeze_cgroups
        _init_dirs

        echo "Starting RAPL recorder..."
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/record_rapl.py" ./data/rapl_raw.json &
        rapl_pid=$!

        for i in $(seq 1 "$N"); do
            _run_experiment "$i"
        done

        echo "Stopping RAPL recorder..."
        kill -TERM "$rapl_pid" 2>/dev/null || true
        wait "$rapl_pid" 2>/dev/null || true

        echo "Extracting RAPL data per experiment..."
        local -a _start_ts=()
        local _ts _i _exp _cur _nxt
        while IFS= read -r _ts; do
            [[ -n "$_ts" ]] && _start_ts+=("$_ts")
        done < <(awk -F, 'NR>1 {print $1}' ./data/timestamps.csv)

        for _i in "${!_start_ts[@]}"; do
            _exp=$(( _i + 1 ))
            _cur=${_start_ts[$_i]}
            if (( _i + 1 < ${#_start_ts[@]} )); then
                _nxt=${_start_ts[$(( _i + 1 ))]}
            else
                _nxt=9999999999
            fi
            jq --argjson start "$_cur" --argjson end "$_nxt" \
              '[.[] | select(.timestamp >= $start and .timestamp < $end)]' \
              ./data/rapl_raw.json > "./data/rapl/$_exp.json" 2>/dev/null || echo "[]" > "./data/rapl/$_exp.json"
            echo "  Experiment $_exp: $_cur → $_nxt"
        done

        # Extract SmartWatts data for reference
        if [[ -d "$SCRIPT_DIR/data" ]] && find "$SCRIPT_DIR/data" -name "PowerReport.csv" 2>/dev/null | head -1 &>/dev/null; then
            echo "Extracting SmartWatts CSV data..."
            "$SCRIPT_DIR/extract.sh"
        fi

        local local_data="$SCRIPT_DIR/overhead/data/${SYSTEM}/${tag}"
        mkdir -p "$local_data"
        cp -r ./data/. "$local_data/"
        "$TOP_DIR/cleanup.sh"

        [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

        _thaw_cgroups
        _cleanup_stress_cgroup
        _restore_noise

        _rapl_plot "$tag"
        _curate_rapl "$tag"
        _report_metrics "$tag"

        echo "  → Results saved to $local_data"
        echo "  → Curated results in $SCRIPT_DIR/overhead/results/${SYSTEM}/${tag}/"
    done

    [[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
        chown -R "${OWNER_USER}:${OWNER_GROUP}" "$SCRIPT_DIR/overhead/"

    echo ""
    echo "Done. All tags evaluated."
    echo "Re-plot anytime:  ./smartwatts/overhead.sh plot [extra-args]"
}

_main "$@"
