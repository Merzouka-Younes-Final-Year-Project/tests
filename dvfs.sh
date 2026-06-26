#!/bin/bash
# set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# dvfs.sh — DVFS experiments (energy-diff & validation)
#
# Two modes:
#   energy-diff  — proves high freq×short duration uses more energy than
#                  low freq×long duration (bar chart)
#   validation   — shows error in CPU-time-based attribution by using a
#                  coarse scaphandre sampling interval (consumer overlay)
#
# Usage:
#   ./dvfs.sh --energy-diff [N]    Run N energy-diff experiments (default 1)
#   ./dvfs.sh <N>                  Run N validation experiments (each runs 2×)
#   ./dvfs.sh plot [ARGS]          Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM         — hardware identifier, used in output paths
#   WORKLOAD_CPU   — core index of stressor
#   IDLE_CPUS      — idle CPU list
#   IRQ_CPU        — IRQ sink CPU
#
# Timing variables (set in .env, defaults below):
#   DVFS_PRE_STRESS     — idle before first stressor (default: 30)
#   DVFS_POST_STRESS    — idle after all stressors (default: 30)
#   DVFS_STEP_DURATION  — per-phase stress duration (default: 30)
#   WARMUP_DURATION     — warm-up before experiments (default: 300)
#   DVFS_ENERGY_DIFF_TAG — tag to use for energy-diff mode (default: v_test)
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── DVFS-specific defaults (override common.sh) ──────────────────────────────
DVFS_PRE_STRESS=30
DVFS_POST_STRESS=${DVFS_PRE_STRESS}
DVFS_STEP_DURATION=30
DVFS_ENERGY_DIFF_TAG=v_test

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

    DVFS_ENERGY_DIFF_TAG="${DVFS_ENERGY_DIFF_TAG:-v_test}"
}

_estimate_minutes_energy_diff() {
    local n=$1
    local per_experiment=$(( DVFS_PRE_STRESS + DVFS_STEP_DURATION + DVFS_STEP_DURATION + DVFS_STEP_DURATION * 2 + DVFS_POST_STRESS ))
    echo $(( n * per_experiment / 60 ))
}

_estimate_minutes_validation() {
    local n=$1 num_tags=${#TAGS[@]}
    # Each experiment runs the sequence 2×
    local per_run=$(( DVFS_STEP_DURATION * 4 + DVFS_STEP_DURATION + DVFS_STEP_DURATION + DVFS_STEP_DURATION * 2 + DVFS_PRE_STRESS ))
    local per_experiment=$(( per_run * 2 ))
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

# ── Energy-diff experiment ─────────────────────────────────────────────────────

_run_experiment_energy_diff() {
    local experiment_index=$1

    echo "=== DVFS Energy-Diff Experiment ${experiment_index} ==="

    for cpu in "${IDLE_CPU_ARRAY[@]}" "$WORKLOAD_CPU"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    local TS_START
    TS_START=$(date +%s)
    echo "  [1] Pre-stress idle (${DVFS_PRE_STRESS}s)..."
    sleep "${DVFS_PRE_STRESS}"

    local max_freq max_freq_mhz
    max_freq=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/cpuinfo_max_freq")
    max_freq_mhz=$(( max_freq / 1000 ))
    local half_freq_mhz=$(( max_freq_mhz / 2 ))

    # ── Phase 1: high frequency, short duration
    echo "  [2] Phase 1: freq = ${max_freq_mhz} MHz, stressor on CPU ${WORKLOAD_CPU} (${DVFS_STEP_DURATION}s)"
    cpupower -c "$WORKLOAD_CPU" idle-set -D 0 2>/dev/null || true
    cpupower frequency-set -g userspace -u "${max_freq_mhz}MHz" -d "${max_freq_mhz}MHz" >/dev/null
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "$(( DVFS_STEP_DURATION + 5 ))s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid=$!
    local TS_STRESSOR_1
    TS_STRESSOR_1=$(date +%s)
    sleep "${DVFS_STEP_DURATION}"

    kill "$stress_pid" 2>/dev/null || true
    wait "$stress_pid" 2>/dev/null || true
    cpupower -c "$WORKLOAD_CPU" idle-set --enable-all 2>/dev/null || true
    local TS_STOPPED_1
    TS_STOPPED_1=$(date +%s)

    # ── Inter-phase rest
    echo "  [3] Inter-phase rest (${DVFS_STEP_DURATION}s)..."
    sleep "${DVFS_STEP_DURATION}"

    # ── Phase 2: half frequency, double duration
    echo "  [4] Phase 2: freq = ${half_freq_mhz} MHz, stressor on CPU ${WORKLOAD_CPU} ($(( DVFS_STEP_DURATION * 2 ))s)"
    cpupower -c "$WORKLOAD_CPU" idle-set -D 0 2>/dev/null || true
    cpupower frequency-set -g userspace -u "${half_freq_mhz}MHz" -d "${half_freq_mhz}MHz" >/dev/null
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "$(( DVFS_STEP_DURATION * 2 + 5 ))s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid_2=$!
    local TS_STRESSOR_2
    TS_STRESSOR_2=$(date +%s)
    sleep "$(( DVFS_STEP_DURATION * 2 ))"

    kill "$stress_pid_2" 2>/dev/null || true
    wait "$stress_pid_2" 2>/dev/null || true
    cpupower -c "$WORKLOAD_CPU" idle-set --enable-all 2>/dev/null || true
    local TS_STOPPED_2
    TS_STOPPED_2=$(date +%s)

    # ── Post-stress idle
    echo "  [5] Post-stress idle (${DVFS_POST_STRESS}s)..."
    sleep "${DVFS_POST_STRESS}"
    local TS_END
    TS_END=$(date +%s)

    echo "${TS_START},${TS_STRESSOR_1},${TS_STOPPED_1},${TS_STRESSOR_2},${TS_STOPPED_2},${TS_END}" >> ./data/timestamps.csv

    echo "  DVFS Energy-Diff Experiment ${experiment_index} done."
}

# ── Validation experiment ──────────────────────────────────────────────────────

_run_experiment_validation() {
    local experiment_index=$1

    echo "=== DVFS Validation Experiment ${experiment_index} ==="

    for cpu in "${IDLE_CPU_ARRAY[@]}" "$WORKLOAD_CPU"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    local max_freq max_freq_mhz
    max_freq=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/cpuinfo_max_freq")
    max_freq_mhz=$(( max_freq / 1000 ))
    local half_freq_mhz=$(( max_freq_mhz / 2 ))
    local second_cpu="${IDLE_CPU_ARRAY[0]:-$WORKLOAD_CPU}"

    local all_runs_timestamps=()

    for run_idx in 1 2; do
        echo "  --- Run ${run_idx}/2 ---"

        local TS_START
        TS_START=$(date +%s)
        echo "  [${run_idx}.1] Baseline (${DVFS_STEP_DURATION}s × 4 = $(( DVFS_STEP_DURATION * 4 ))s)..."
        sleep "$(( DVFS_STEP_DURATION * 4 ))"

        # ── Phase 1: high frequency on WORKLOAD_CPU
        echo "  [${run_idx}.2] Phase 1: freq = ${max_freq_mhz} MHz, stressor on CPU ${WORKLOAD_CPU} (${DVFS_STEP_DURATION}s)"
        cpupower -c "$WORKLOAD_CPU" idle-set -D 0 2>/dev/null || true
        cpupower frequency-set -g userspace -u "${max_freq_mhz}MHz" -d "${max_freq_mhz}MHz" >/dev/null
        taskset -c "${WORKLOAD_CPU}" \
            ./stress-ng \
            -c 1 -t "$(( DVFS_STEP_DURATION + 5 ))s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
        local stress_pid_1=$!
        local TS_STRESSOR_1
        TS_STRESSOR_1=$(date +%s)
        sleep "${DVFS_STEP_DURATION}"

        kill "$stress_pid_1" 2>/dev/null || true
        wait "$stress_pid_1" 2>/dev/null || true
        cpupower -c "$WORKLOAD_CPU" idle-set --enable-all 2>/dev/null || true
        local TS_STOPPED_1
        TS_STOPPED_1=$(date +%s)

        # ── Inter-phase rest
        echo "  [${run_idx}.3] Inter-phase rest (${DVFS_STEP_DURATION}s)..."
        sleep "${DVFS_STEP_DURATION}"

        # ── Phase 2: half frequency on second CPU
        echo "  [${run_idx}.4] Phase 2: freq = ${half_freq_mhz} MHz, stressor on CPU ${second_cpu} ($(( DVFS_STEP_DURATION * 2 ))s)"
        cpupower -c "$second_cpu" idle-set -D 0 2>/dev/null || true
        cpupower frequency-set -g userspace -u "${half_freq_mhz}MHz" -d "${half_freq_mhz}MHz" >/dev/null
        taskset -c "$second_cpu" \
            ./stress-ng \
            -c 1 -t "$(( DVFS_STEP_DURATION * 2 + 5 ))s" --taskset "${second_cpu}" --cpu-method prime -q &
        local stress_pid_2=$!
        local TS_STRESSOR_2
        TS_STRESSOR_2=$(date +%s)
        sleep "$(( DVFS_STEP_DURATION * 2 ))"

        kill "$stress_pid_2" 2>/dev/null || true
        wait "$stress_pid_2" 2>/dev/null || true
        cpupower -c "$second_cpu" idle-set --enable-all 2>/dev/null || true
        local TS_STOPPED_2
        TS_STOPPED_2=$(date +%s)

        # ── Post-phase settle for sample alignment
        echo "  [${run_idx}.5] Post-phase settle (${DVFS_PRE_STRESS}s)..."
        sleep "${DVFS_PRE_STRESS}"
        local TS_END
        TS_END=$(date +%s)

        all_runs_timestamps+=("${TS_START},${TS_STRESSOR_1},${TS_STOPPED_1},${TS_STRESSOR_2},${TS_STOPPED_2},${TS_END}")
    done

    for row in "${all_runs_timestamps[@]}"; do
        echo "$row" >> ./data/timestamps.csv
    done

    echo "  DVFS Validation Experiment ${experiment_index} done."
}

# ── Plotting ───────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1 mode=$2
    shift 2
    local extra_args=("$@")
    local data_dir="dvfs/data/${SYSTEM}/${tag}/${mode}"
    [[ -d "$data_dir" ]] || { echo "  No data for $tag/${mode}, skipping plots."; return; }
    echo "  Plotting $tag/${mode}..."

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

    # Mode-specific plot
    if [[ "$mode" == "energy-diff" ]]; then
        venv/bin/python scripts/dvfs_plot.py energy-diff \
            --data-dir "$data_dir" \
            --output "$data_dir/experiment_results.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    elif [[ "$mode" == "validation" ]]; then
        venv/bin/python scripts/dvfs_plot.py validation \
            --data-dir "$data_dir" \
            --output "$data_dir/experiment_results.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
}

# ── Curation ───────────────────────────────────────────────────────────────────

_curate_graphs() {
    local tag=$1 mode=$2
    local src="dvfs/data/${SYSTEM}/${tag}/${mode}"
    local dst="dvfs/results/${SYSTEM}/${tag}/${mode}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_socket.png consumption_consumer.png \
             consumption_overhead.png consumption_core_domain.png experiment_results.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
    for metric in consumption; do
        for cpu in "$WORKLOAD_CPU" "${IDLE_CPU_ARRAY[@]}"; do
            local plot="$src/cores/${cpu}/${metric}.png"
            [[ -f "$plot" ]] && cp "$plot" "${dst}/${metric}_core_${cpu}.png"
        done
    done
}

_report_metrics() {
    local tag=$1 mode=$2
    local data_dir="dvfs/data/${SYSTEM}/${tag}/${mode}"
    local metrics_file="dvfs/results/${SYSTEM}/${tag}/${mode}/metrics"
    [[ -d "$data_dir/consumer" ]] || return 0
    mkdir -p "$(dirname "$metrics_file")"
    venv/bin/python scripts/report_error.py --data-dir "$data_dir" --input-dir "$data_dir/consumer" --metric all \
        > "$metrics_file" 2>&1 || true
    echo "  → Metrics saved to $metrics_file"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    # Determine which modes to re-plot: check which data dirs exist
    for tag in "${TAGS[@]}"; do
        for mode in energy-diff validation; do
            check_dir="dvfs/data/${SYSTEM}/${tag}/${mode}"
            [[ -d "$check_dir" ]] || continue
            _run_tag_plots "$tag" "$mode" "$@"
            _curate_graphs "$tag" "$mode"
            _report_metrics "$tag" "$mode"
        done
    done
    exit 0
fi

_mode="validation"
if [[ "${1:-}" == "--energy-diff" ]]; then
    _mode="energy-diff"
    shift
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage:"
    echo "  $0 --energy-diff [N]    Run N energy-diff experiments"
    echo "  $0 <N>                  Run N validation experiments"
    echo "  $0 plot [plot-args]     Re-generate and curate plots"
    exit 1
fi

_ensure_binaries

echo "Archiving existing data and results..."
_archive_all_existing "dvfs"

_check_governor
_check_isolcpus

if [[ "$_mode" == "energy-diff" ]]; then
    ESTIMATED=$(_estimate_minutes_energy_diff "$N")
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  DVFS Energy-Diff — ${N} experiment(s)"
    printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
    echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}"
    echo "  Tag: ${DVFS_ENERGY_DIFF_TAG}"
    echo "  Timings: PRE=${DVFS_PRE_STRESS}s  STEP_DUR=${DVFS_STEP_DURATION}s  POST=${DVFS_POST_STRESS}s"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
else
    ESTIMATED=$(_estimate_minutes_validation "$N")
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  DVFS Validation — ${N} experiment(s) × 2 runs, ${#TAGS[@]} tags"
    printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
    echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}  |  Second CPU: ${IDLE_CPU_ARRAY[0]:-$WORKLOAD_CPU}"
    echo "  Timings: PRE=${DVFS_PRE_STRESS}s  STEP_DUR=${DVFS_STEP_DURATION}s  POST=${DVFS_POST_STRESS}s  WARMUP=${WARMUP_DURATION}s"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
fi
sleep 3

[[ -f bin/scaphandre ]] && cp bin/scaphandre bin/scaphandre.bak

_restore_bin() {
    if [[ -f bin/scaphandre.bak ]]; then
        mv bin/scaphandre.bak bin/scaphandre
    fi
}
trap _restore_bin EXIT

# ── Process tags ──────────────────────────────────────────────────────────────

if [[ "$_mode" == "energy-diff" ]]; then
    TAGS_TO_RUN=("$DVFS_ENERGY_DIFF_TAG")
else
    TAGS_TO_RUN=("${TAGS[@]}")
fi

for tag in "${TAGS_TO_RUN[@]}"; do
    echo "════════════════════════════════════════════════════"
    echo "  TAG: $tag  |  Mode: $_mode"
    echo "════════════════════════════════════════════════════"

    cp "bin/$tag" bin/scaphandre
    chmod +x bin/scaphandre

    sudo -v
    _reduce_noise
    _init_dirs
    # _warmup

    echo "Starting energy measurement tool..."
    if [[ "$_mode" == "validation" ]]; then
        samp_interval=$(( DVFS_STEP_DURATION * 4 ))
        ./bin/scaphandre -vvvv json -s "${samp_interval}" \
            --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    else
        ./bin/scaphandre -vvvv json \
            --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    fi
    scaphandre_pid=$!
    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    sleep 2

    # CSV header
    echo "start,stressor_1,stopped_1,stressor_2,stopped_2,end" > ./data/timestamps.csv

    if [[ "$_mode" == "energy-diff" ]]; then
        for i in $(seq 1 "$N"); do
            _run_experiment_energy_diff "$i"
        done
    else
        for i in $(seq 1 "$N"); do
            _run_experiment_validation "$i"
        done
    fi

    echo "Stopping energy measurement tool..."
    kill "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    local_data="dvfs/data/${SYSTEM}/${tag}/${_mode}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _restore_noise

    _run_tag_plots "$tag" "$_mode"
    _curate_graphs "$tag" "$_mode"
    _report_metrics "$tag" "$_mode"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in dvfs/results/${SYSTEM}/${tag}/${_mode}/"
done

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" dvfs/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./dvfs.sh plot [extra-args]"
