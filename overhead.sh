#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# overhead.sh — Scaphandre overhead measurement experiments
#
# Measures the tool's overhead by comparing core domain (or socket) power
# consumption before and after scaphandre starts, under minimal-noise conditions.
# Non-essential cgroups are frozen to reduce system noise.
#
# Usage:
#   ./overhead.sh <N>          Run N experiments per tag (full pipeline)
#   ./overhead.sh plot [ARGS]  Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM            — hardware identifier, used in output paths
#   WORKLOAD_CPU      — fallback default
#   IDLE_CPUS         — idle CPU list
#   IRQ_CPU           — IRQ sink CPU
#
# Optional .env variables:
#   PRE_SCAPHANDRE    — settle time before starting scaphandre (default: 120)
#   POST_SCAPHANDRE   — settle time after starting scaphandre (default: 120)
#   ESSENTIAL_CGROUPS — cgroups to exclude from freezing (space-separated names)
#                       default: init.scope system.slice user.slice stress-ng.slice
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── Overhead-specific defaults ───────────────────────────────────────────────
PRE_SCAPHANDRE=120
POST_SCAPHANDRE=120

ESSENTIAL_CGROUPS=(
    init.scope
    system.slice
    user.slice
    # stress-ng.slice must never be frozen: docker leaves it behind after each
    # run, and freezing it freezes every new stress-ng container at birth
    # (see _cleanup_stress_cgroup in common.sh).
    stress-ng.slice
)

TAGS=(
    v_minimal
    v1
)

RESERVED_BIN_NAMES=(scaphandre v2)

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || {
        echo "ERROR: .env not found."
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
    local per_tag=$(( n * per_experiment ))
    echo $(( num_tags * per_tag / 60 ))
}

_is_reserved() {
    local name=$1
    for r in "${RESERVED_BIN_NAMES[@]}"; do
        [[ "$name" == "$r" ]] && return 0
    done
    return 1
}

_ensure_binaries() {
    local scaphandre_dir="../scaphandre"
    local missing=()
    for tag in "${TAGS[@]}"; do
        [[ -f "bin/$tag" ]] || missing+=("$tag")
    done
    [[ ${#missing[@]} -eq 0 ]] && return 0

    echo "Missing binaries: ${missing[*]}"
    [[ -d "$scaphandre_dir" ]] || { echo "ERROR: $scaphandre_dir not found."; exit 1; }

    mkdir -p bin

    _overhead_orig_commit=$(git -C "$scaphandre_dir" rev-parse HEAD)
    _overhead_orig_branch=$(git -C "$scaphandre_dir" symbolic-ref --short HEAD 2>/dev/null || echo "")

    _overhead_restore_repo() {
        if [[ -n "$_overhead_orig_branch" ]]; then
            git -C "$scaphandre_dir" checkout "$_overhead_orig_branch" 2>/dev/null || true
        else
            git -C "$scaphandre_dir" checkout main 2>/dev/null || git -C "$scaphandre_dir" checkout master 2>/dev/null || true
        fi
    }
    trap _overhead_restore_repo EXIT

    for tag in "${missing[@]}"; do
        _is_reserved "$tag" && { echo "ERROR: tag '$tag' clashes with a reserved bin/ name."; exit 1; }
        echo "=== Compiling $tag ==="
        git -C "$scaphandre_dir" checkout "$tag"
        if ! cargo build --release --manifest-path "$scaphandre_dir/Cargo.toml"; then
            echo "ERROR: cargo build failed for tag $tag"
            exit 1
        fi
        cp "$scaphandre_dir/target/release/scaphandre" "bin/$tag"
        chmod +x "bin/$tag"
        echo "  → bin/$tag"
    done

    trap - EXIT
    _overhead_restore_repo
}

_init_dirs() {
    mkdir -p ./data/rapl

    echo "Cleaning up RAPL data..."
    rm -f ./data/rapl_raw.json ./data/rapl/*.json 2>/dev/null || true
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
        echo $cg
        echo 1 | tee "$cg" || true
    done
}

_thaw_cgroups() {
    echo "Thawing cgroups..."
    for cg in /sys/fs/cgroup/*/cgroup.freeze; do
        echo 0 | sudo tee "$cg" > /dev/null 2>&1 || true
    done
}

# ── Experiment ─────────────────────────────────────────────────────────────────

_run_experiment() {
    local experiment_index=$1

    echo "=== Overhead Experiment ${experiment_index} ==="

    local TS_START
    TS_START=$(date +%s)

    echo "  [1] Settle before scaphandre (${PRE_SCAPHANDRE}s)..."
    sleep "${PRE_SCAPHANDRE}"

    timeout=${POST_SCAPHANDRE}
    echo "Starting scaphandre (timeout=${timeout}s)..."
    ./bin/scaphandre json -t "${timeout}" > /dev/null 2>&1 &
    scaphandre_pid=$!

    local TS_ENABLE
    TS_ENABLE=$(date +%s)


    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    echo "  [2] Scaphandre started, settle (${POST_SCAPHANDRE}s)..."
    sleep "${POST_SCAPHANDRE}"

    echo "Waiting for scaphandre to finish..."
    wait "$scaphandre_pid" 2>/dev/null || true
    kill -0 "$scaphandre_pid" 2>/dev/null && kill -9 "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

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
    local data_dir="overhead/data/${SYSTEM}/${tag}"
    [[ -d "$data_dir/rapl" ]] || { echo "  No RAPL data for $tag, skipping plot."; return; }
    echo "  Plotting RAPL power for $tag..."
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/rapl" \
        --metrics power_w \
        --output "$data_dir/consumption_rapl.png" \
        --y-label "Power (W)" \
        "${extra_args[@]+"${extra_args[@]}"}"
}

_curate_rapl() {
    local tag=$1
    local src="overhead/data/${SYSTEM}/${tag}"
    local dst="overhead/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    [[ -f "$src/consumption_rapl.png" ]] && cp "$src/consumption_rapl.png" "$dst/"
}

_report_metrics() {
    local tag=$1
    local data_dir="overhead/data/${SYSTEM}/${tag}"
    local results_dir="overhead/results/${SYSTEM}/${tag}"
    [[ -d "$data_dir/rapl" ]] || return 0
    mkdir -p "$results_dir"

    echo "  Computing overhead metrics..."
    venv/bin/python scripts/report_overhead.py \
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

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 <N>  or  $0 plot [plot-args]"
    exit 1
fi

_ensure_binaries

echo "Archiving existing data and results..."
_archive_all_existing "overhead"

_check_governor
_check_isolcpus

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Overhead Measurement — ${N} experiment(s) per tag, ${#TAGS[@]} tags"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}"
echo "  Timings: PRE_SCAPHANDRE=${PRE_SCAPHANDRE}s  POST_SCAPHANDRE=${POST_SCAPHANDRE}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

[[ -f bin/scaphandre ]] && cp bin/scaphandre bin/scaphandre.bak

_restore_bin() {
    if [[ -f bin/scaphandre.bak ]]; then
        mv bin/scaphandre.bak bin/scaphandre
    fi
}
trap _restore_bin EXIT

for tag in "${TAGS[@]}"; do
    echo "════════════════════════════════════════════════════"
    echo "  TAG: $tag"
    echo "════════════════════════════════════════════════════"

    cp "bin/$tag" bin/scaphandre
    chmod +x bin/scaphandre

    sudo -v
    _cleanup_stress_cgroup
    _reduce_noise
    _freeze_cgroups
    _init_dirs

    # No warmup per spec


    echo "start,enable,end" > ./data/timestamps.csv

    echo "Starting RAPL recorder..."
    venv/bin/python scripts/record_rapl.py ./data/rapl_raw.json &
    rapl_pid=$!

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    echo "Stopping RAPL recorder..."
    kill -TERM "$rapl_pid" 2>/dev/null || true
    wait "$rapl_pid" 2>/dev/null || true

    echo "Extracting RAPL data per experiment..."
    declare -a _start_ts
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

    local_data="overhead/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"
    ./cleanup.sh

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _thaw_cgroups
    _cleanup_stress_cgroup
    _restore_noise

    _rapl_plot "$tag"
    _curate_rapl "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in overhead/results/${SYSTEM}/${tag}/"
done

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" overhead/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./overhead.sh plot [extra-args]"
