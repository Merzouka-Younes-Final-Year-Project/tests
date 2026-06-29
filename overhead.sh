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
#                       default: init.scope system.slice user.slice
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── Overhead-specific defaults ───────────────────────────────────────────────
PRE_SCAPHANDRE=120
POST_SCAPHANDRE=120

ESSENTIAL_CGROUPS=(
    init.scope
    system.slice
    user.slice
)

TAGS=(
    v_test
    v1
)

RESERVED_BIN_NAMES=(scaphandre v2)

_OVERHEAD_CGROUP="/sys/fs/cgroup/experiment.scope"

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

    if [[ -n "${ESSENTIAL_CGROUPS:-}" ]]; then
        read -ra ESSENTIAL_CGROUPS <<< "$ESSENTIAL_CGROUPS"
    fi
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

_compute_timeout() {
    echo $(( 2 + N * ( PRE_SCAPHANDRE + POST_SCAPHANDRE ) + 30 ))
}

_init_dirs() {
    mkdir -p ./data/consumer ./data/socket ./data/host ./data/overhead

    echo "Cleaning up timestamp files and energy data..."
    > ./data/energy.json
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

# ── Cgroup noise reduction ────────────────────────────────────────────────────

_enter_experiment_cgroup() {
    sudo mkdir -p "$_OVERHEAD_CGROUP"
    echo $$ | sudo tee "$_OVERHEAD_CGROUP/cgroup.procs" > /dev/null 2>&1 || true
}

_freeze_cgroups() {
    _enter_experiment_cgroup

    echo "Freezing non-essential cgroups..."
    for cg in /sys/fs/cgroup/*/cgroup.freeze; do
        local name
        name=$(basename "$(dirname "$cg")")
        for e in "${ESSENTIAL_CGROUPS[@]}"; do
            [[ "$name" == "$e" ]] && continue 2
        done
        echo 1 | sudo tee "$cg" > /dev/null 2>&1 || true
    done
}

_thaw_cgroups() {
    echo "Thawing cgroups..."
    for cg in /sys/fs/cgroup/*/cgroup.freeze; do
        echo 0 | sudo tee "$cg" > /dev/null 2>&1 || true
    done
    sudo rmdir "$_OVERHEAD_CGROUP" 2>/dev/null || true
}

# ── Experiment ─────────────────────────────────────────────────────────────────

_run_experiment() {
    local experiment_index=$1

    echo "=== Overhead Experiment ${experiment_index} ==="

    local TS_START
    TS_START=$(date +%s)
    echo "  [1] Settle before scaphandre (${PRE_SCAPHANDRE}s)..."
    sleep "${PRE_SCAPHANDRE}"

    local TS_ENABLE
    TS_ENABLE=$(date +%s)
    echo "  [2] Scaphandre started, settle (${POST_SCAPHANDRE}s)..."
    sleep "${POST_SCAPHANDRE}"

    local TS_END
    TS_END=$(date +%s)

    echo "${TS_START},${TS_ENABLE},${TS_END}" >> ./data/timestamps.csv
    echo "  Overhead Experiment ${experiment_index} done."
}

# ── Plotting ───────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="overhead/data/${SYSTEM}/${tag}"
    [[ -d "$data_dir" ]] || { echo "  No data for $tag, skipping plots."; return; }
    echo "  Plotting $tag..."
    for metric in socket host; do
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/$metric" \
            --metrics consumption,activation,idle,background \
            --output "$data_dir/consumption_${metric}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/socket" \
        --metrics core_domain_consumption,core_domain_background \
        --output "$data_dir/consumption_core_domain.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    for metric in consumer overhead; do
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/$metric" \
            --metrics consumption \
            --output "$data_dir/consumption_${metric}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    for core_dir in "$data_dir/cores/"/*/; do
        [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics consumption \
            --output "$core_dir/consumption.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/cores_sum" \
        --metrics cores_sum,reference \
        --output "$data_dir/consumption_cores_sum.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
}

_curate_graphs() {
    local tag=$1
    local src="overhead/data/${SYSTEM}/${tag}"
    local dst="overhead/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_socket.png consumption_consumer.png \
             consumption_overhead.png consumption_core_domain.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
    for metric in consumption; do
        local idle_core="${IDLE_CPU_ARRAY[0]}"
        local idle_plot="$src/cores/${idle_core}/${metric}.png"
        [[ -f "$idle_plot" ]] && cp "$idle_plot" "${dst}/${metric}_core_idle_${idle_core}.png"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="overhead/data/${SYSTEM}/${tag}"
    local results_dir="overhead/results/${SYSTEM}/${tag}"
    [[ -d "$data_dir/socket" ]] || return 0
    mkdir -p "$results_dir"

    # Pre-scan: if any record has null core_domain_consumption, fall back to socket consumption
    local field="core_domain_consumption"
    for f in "$data_dir/socket"/*.json; do
        if jq -e 'any(.core_domain_consumption == null)' "$f" > /dev/null 2>&1; then
            field="consumption"
            echo "  core_domain_consumption unavailable, falling back to socket consumption"
            break
        fi
    done

    echo "  Computing overhead metrics (field=$field)..."
    venv/bin/python scripts/report_overhead.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/socket" \
        --split-column enable \
        --before-column start \
        --after-column end \
        --field "$field" \
        --total-field consumption \
        --metric all > "$results_dir/metrics" 2>&1 || true
    echo "  → Metrics saved to $results_dir/metrics"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    for tag in "${TAGS[@]}"; do
        _run_tag_plots "$tag" "$@"
        _curate_graphs "$tag"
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
    _reduce_noise
    _freeze_cgroups
    _init_dirs

    # No warmup per spec

    timeout=$(_compute_timeout)
    echo "Starting energy measurement tool (timeout=${timeout}s)..."
    ./bin/scaphandre -vvvv json -t "${timeout}" \
        --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    scaphandre_pid=$!
    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    sleep 2

    echo "start,enable,end" > ./data/timestamps.csv

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    echo "Waiting for scaphandre to finish..."
    wait "$scaphandre_pid" 2>/dev/null || true
    kill -0 "$scaphandre_pid" 2>/dev/null && kill -9 "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    local_data="overhead/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _thaw_cgroups
    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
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
