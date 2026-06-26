#!/bin/bash
# set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# dvfs.sh — DVFS frequency sweep experiments (package-wide frequency)
#
# Sweeps the entire package frequency down and adds cumulative stressors on
# more cores (WI = {WORKLOAD_CPU} ∪ IDLE_CPUS) at each step to keep total
# socket/core-domain power constant. This validates that per-core power
# reporting correctly reflects frequency changes.
#
# Usage:
#   ./dvfs.sh <N>          Run N experiments per tag (full pipeline)
#   ./dvfs.sh plot [ARGS]  Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM         — hardware identifier, used in output paths
#   WORKLOAD_CPU   — core index of stressor
#   IDLE_CPUS      — idle CPU list
#   IRQ_CPU        — IRQ sink CPU
#
# Timing variables (set in .env, defaults below):
#   DVFS_PRE_STRESS     — idle before stressor starts (default: 30)
#   DVFS_POST_STRESS    — idle after stressor stops (default: 30)
#   DVFS_STEP_DURATION  — settling between freq steps (default: 30)
#   WARMUP_DURATION     — warm-up before experiments (default: 300)
#   DVFS_STEPS          — number of frequency steps (default: 4)
#                         (capped to |WI| automatically)
#   DVFS_MIN_PERCENT    — minimum frequency as % of max (default: 80)
#                         sweep goes from 100% down to this %
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── DVFS-specific defaults (override common.sh) ──────────────────────────────
DVFS_PRE_STRESS=30
DVFS_POST_STRESS=${DVFS_PRE_STRESS}
DVFS_STEP_DURATION=30
DVFS_STEPS=4
DVFS_MIN_PERCENT=80

TAGS=(
    v_test
)

RESERVED_BIN_NAMES=(scaphandre scaphandre.bak v1 v2)

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found."; exit 1; }
    source "$env_file"
    for var in SYSTEM WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done
    _parse_idle_cpus
    _compute_masks
    _read_hw_freq "$WORKLOAD_CPU"

    # Build workload set (order determines step sequence)
    WI=("$WORKLOAD_CPU" "${IDLE_CPU_ARRAY[@]}")
    DVFS_NUM_STEPS=$DVFS_STEPS
    (( DVFS_NUM_STEPS > ${#WI[@]} )) && DVFS_NUM_STEPS=${#WI[@]}
    (( DVFS_NUM_STEPS > 0 )) || { echo "ERROR: No cores available for WI (DVFS_STEPS=0)"; exit 1; }

    # Validate min percent range
    DVFS_MIN_PERCENT=${DVFS_MIN_PERCENT:-80}
    (( DVFS_MIN_PERCENT > 0 && DVFS_MIN_PERCENT <= 100 )) || { echo "ERROR: DVFS_MIN_PERCENT=$DVFS_MIN_PERCENT must be 1-100"; exit 1; }
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    local per_experiment=$(( DVFS_PRE_STRESS + DVFS_NUM_STEPS * DVFS_STEP_DURATION + DVFS_POST_STRESS ))
    local per_tag=$(( WARMUP_DURATION + n * per_experiment ))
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

    _dvfs_orig_commit=$(git -C "$scaphandre_dir" rev-parse HEAD)
    _dvfs_orig_branch=$(git -C "$scaphandre_dir" symbolic-ref --short HEAD 2>/dev/null || echo "")

    _dvfs_restore_repo() {
        if [[ -n "$_dvfs_orig_branch" ]]; then
            git -C "$scaphandre_dir" checkout "$_dvfs_orig_branch" 2>/dev/null || true
        else
            git -C "$scaphandre_dir" checkout main 2>/dev/null || git -C "$scaphandre_dir" checkout master 2>/dev/null || true
        fi
    }
    trap _dvfs_restore_repo EXIT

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
    _dvfs_restore_repo
}

_init_dirs() {
    mkdir -p ./data/consumer ./data/socket ./data/host ./data/overhead
    > ./data/energy.json
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

_run_experiment() {
    local experiment_index=$1

    echo "=== DVFS Experiment ${experiment_index} ==="

    # ── Enable C-states on all WI cores for a clean slate
    for cpu in "${WI[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    # ── Pre-stress idle
    local TS_START
    TS_START=$(date +%s)
    echo "  [1] Pre-stress idle (${DVFS_PRE_STRESS}s)..."
    sleep "${DVFS_PRE_STRESS}"

    # ── Read hardware max frequency, derive min from percentage
    local max_freq min_freq
    max_freq=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/cpuinfo_max_freq")
    min_freq=$(( max_freq * DVFS_MIN_PERCENT / 100 ))

    # ── Calculate step size (kHz)
    local step_khz=$(( (max_freq - min_freq) / DVFS_NUM_STEPS ))

    # ── Build timestamps list
    local timestamps=("$TS_START")

    # ── Track stressor PIDs
    local stress_pids=()

    # ── Sweep through steps (set package freq, add cumulative stressors)
    for (( step=1; step<=DVFS_NUM_STEPS; step++ )); do
        local idx=$(( step - 1 ))
        local cpu="${WI[$idx]}"
        local freq_khz=$(( max_freq - idx * step_khz ))
        (( freq_khz < min_freq )) && freq_khz=$min_freq
        local freq_mhz=$(( freq_khz / 1000 ))

        echo "  [2.${step}] Step ${step}/${DVFS_NUM_STEPS}: freq=${freq_khz} kHz, cpu=${cpu}"

        # Set package-wide frequency (no -c flag → all CPUs in the package)
        cpupower frequency-set -g userspace -u "${freq_mhz}MHz" -d "${freq_mhz}MHz" >/dev/null

        # Disable C-states and launch stressor on this step's core
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
        taskset -c "$cpu" \
            ./stress-ng \
            -c 1 -t "$(( (DVFS_NUM_STEPS - idx) * DVFS_STEP_DURATION + 10 ))s" \
            --taskset "${cpu}" --cpu-method prime -q &
        stress_pids+=("$!")

        local ts
        ts=$(date +%s)
        timestamps+=("$ts")

        sleep "${DVFS_STEP_DURATION}"
    done

    # ── Stop all stressors
    echo "  [3] Stopping all stressors..."
    kill "${stress_pids[@]}" 2>/dev/null || true
    wait "${stress_pids[@]}" 2>/dev/null || true
    local TS_STOP
    TS_STOP=$(date +%s)
    timestamps+=("$TS_STOP")

    # ── Post-stress idle
    echo "  [4] Post-stress idle (${DVFS_POST_STRESS}s)..."
    sleep "${DVFS_POST_STRESS}"
    local TS_END
    TS_END=$(date +%s)
    timestamps+=("$TS_END")

    # ── Re-enable C-states on all used cores
    for cpu in "${WI[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    # ── Write timestamps CSV row
    local IFS=','
    echo "${timestamps[*]}" >> ./data/timestamps.csv

    echo "  DVFS Experiment ${experiment_index} done."
}

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="dvfs/data/${SYSTEM}/${tag}"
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
    local src="dvfs/data/${SYSTEM}/${tag}"
    local dst="dvfs/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_socket.png consumption_consumer.png consumption_overhead.png consumption_core_domain.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
    for metric in consumption; do
        for cpu in "${WI[@]}"; do
            local plot="$src/cores/${cpu}/${metric}.png"
            [[ -f "$plot" ]] && cp "$plot" "${dst}/${metric}_core_${cpu}.png"
        done
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="dvfs/data/${SYSTEM}/${tag}"
    local metrics_file="dvfs/results/${SYSTEM}/${tag}/metrics"
    [[ -d "$data_dir/consumer" ]] || return 0
    mkdir -p "dvfs/results/${SYSTEM}/${tag}"
    venv/bin/python scripts/report_error.py --data-dir "$data_dir" --input-dir "$data_dir/consumer" --metric all \
        > "$metrics_file" 2>&1 || true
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

_ensure_binaries

echo "Archiving existing data and results..."
_archive_all_existing "dvfs"

_check_governor
_check_isolcpus

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  DVFS Evaluation — ${N} experiment(s) per tag, ${#TAGS[@]} tags"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  WI cores: ${WI[*]}  |  Steps: ${DVFS_NUM_STEPS}"
echo "  Timings: PRE_STRESS=${DVFS_PRE_STRESS}s  STEP_DURATION=${DVFS_STEP_DURATION}s  POST_STRESS=${DVFS_POST_STRESS}s  WARMUP=${WARMUP_DURATION}s  MIN_FREQ=${DVFS_MIN_PERCENT}%"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

[[ -f bin/scaphandre ]] && cp bin/scaphandre bin/scaphandre.bak

_restore_bin() {
    if [[ -f bin/scaphandre.bak ]]; then
        mv bin/scaphandre.bak bin/scaphandre
    fi
}
trap _restore_bin EXIT

# Build timestamps header dynamically from DVFS_NUM_STEPS
_ts_header="start"
for (( s=1; s<=DVFS_NUM_STEPS; s++ )); do
    _ts_header+=",step_${s}"
done
_ts_header+=",stopped,end"

for tag in "${TAGS[@]}"; do
    echo "════════════════════════════════════════════════════"
    echo "  TAG: $tag"
    echo "════════════════════════════════════════════════════"

    cp "bin/$tag" bin/scaphandre
    chmod +x bin/scaphandre

    sudo -v
    _reduce_noise
    _init_dirs
    # _warmup

    echo "Starting energy measurement tool..."
    ./bin/scaphandre -vvvv json --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    scaphandre_pid=$!
    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    sleep 2

    echo "$_ts_header" > ./data/timestamps.csv

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    echo "Stopping energy measurement tool..."
    kill "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    local_data="dvfs/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in dvfs/results/${SYSTEM}/${tag}/"
done

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" dvfs/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./dvfs.sh plot [extra-args]"
