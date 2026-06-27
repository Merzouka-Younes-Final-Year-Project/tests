#!/bin/bash
# set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# dvfs.sh — DVFS experiments (energy-diff & multi-run validation)
#
# Modes:
#   energy-diff  — bar chart proving high freq×short duration uses more energy
#   <N> (default) — multi-run experiment: stressors start before scaphandre,
#                   SETTLE×8 registration baseline → DVFS_RUNS runs
#                   each run: high-freq stressor SETTLEs → idle SETTLEs →
#                   low-freq (50%) stressor SETTLE×2s, with PID-tracked
#                   consumer extraction and standard plot.py overlay
#
# Usage:
#   ./dvfs.sh --energy-diff [N]    Run N energy-diff experiments (default 1)
#   ./dvfs.sh <N>                  Run N multi-run experiments (default 1)
#   ./dvfs.sh plot [ARGS]          Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM         — hardware identifier, used in output paths
#   WORKLOAD_CPU   — core index of stressor
#   IDLE_CPUS      — idle CPU list
#   IRQ_CPU        — IRQ sink CPU
#
# Timing variables (set in .env, defaults below):
#   SETTLE           — base duration for experiment phases (default: 30)
#   DVFS_RUNS        — number of high→idle→low runs per experiment (default: 2)
#   DVFS_PRE_STRESS  — idle before first stressor in energy-diff mode (default: 30)
#   DVFS_POST_STRESS — idle after all stressors in energy-diff mode (default: 30)
#   DVFS_STEP_DURATION — per-phase stress duration in energy-diff mode (default: 30)
#   WARMUP_DURATION     — warm-up before experiments (default: 300)
#   DVFS_ENERGY_DIFF_TAG — tag for energy-diff mode (default: v_test)
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── DVFS-specific defaults (override common.sh) ──────────────────────────────
SETTLE=15
DVFS_RUNS=10
DVFS_PRE_STRESS=30
DVFS_POST_STRESS=${DVFS_PRE_STRESS}
DVFS_STEP_DURATION=30
DVFS_ENERGY_DIFF_TAG=v_test

TAGS=(
    v_test
    v1
)

RESERVED_BIN_NAMES=(scaphandre v2)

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

    DVFS_LOW_CPU="${DVFS_LOW_CPU:-${IDLE_CPU_ARRAY[0]}}"
    DVFS_HIGH_CPU="${DVFS_HIGH_CPU:-$WORKLOAD_CPU}"
    DVFS_PRE_SCAPHANDRE="${DVFS_PRE_SCAPHANDRE:-30}"
    DVFS_ENERGY_DIFF_TAG="${DVFS_ENERGY_DIFF_TAG:-v_test}"
}

_estimate_minutes_energy_diff() {
    local n=$1
    local per_experiment=$(( DVFS_PRE_STRESS + DVFS_STEP_DURATION + DVFS_STEP_DURATION + DVFS_STEP_DURATION * 2 + DVFS_POST_STRESS ))
    echo $(( n * per_experiment / 60 ))
}

_estimate_minutes_validation() {
    local n=$1 num_tags=${#TAGS[@]}
    # SETTLE×8 baseline + DVFS_RUNS × (SETTLE high + SETTLE idle + SETTLE×2 low)
    local per_experiment=$(( SETTLE * 8 + DVFS_RUNS * (SETTLE + SETTLE + SETTLE * 2) ))
    local per_tag=$(( WARMUP_DURATION + DVFS_PRE_SCAPHANDRE + 2 + n * per_experiment ))
    echo $(( num_tags * per_tag / 60 ))
}

_compute_timeout() {
    if [[ "$_mode" == "energy-diff" ]]; then
        echo $(( 2 + N * ( DVFS_PRE_STRESS + DVFS_STEP_DURATION * 4 + DVFS_POST_STRESS ) + 30 ))
    else
        echo $(( 2 + N * ( SETTLE * 8 + DVFS_RUNS * (SETTLE + SETTLE + SETTLE * 2) ) + 30 ))
    fi
}

_extract_dvfs_consumers() {
    local data_dir="./data"

    echo "Extracting DVFS consumers..."
    mkdir -p "$data_dir/consumers/old"
    if ls "$data_dir/consumers"/*.json &>/dev/null 2>/dev/null; then
        mv "$data_dir/consumers"/*.json "$data_dir/consumers/old/" 2>/dev/null || true
    fi

    # Read start timestamps (skip header, same logic as extract.sh)
    local start_ts=()
    while IFS= read -r ts; do
        [[ -n "$ts" ]] && start_ts+=("$ts")
    done < <(awk -F, 'NR>1 {print $1}' "$data_dir/timestamps.csv")
    local n=${#start_ts[@]}
    [[ $n -eq 0 ]] && return

    # Get experiment numbers from extract.sh output (sorted)
    local sorted_exps=()
    for f in "$data_dir/socket"/*.json; do
        [[ -f "$f" ]] || continue
        local num=$(basename "$f" .json)
        [[ "$num" =~ ^[0-9]+$ ]] && sorted_exps+=("$num")
    done
    IFS=$'\n' sorted_exps=($(sort -n <<<"${sorted_exps[*]}"))
    unset IFS
    [[ ${#sorted_exps[@]} -eq 0 ]] && sorted_exps=($(seq 1 "$n"))

    # Load PID arrays
    local high_pids low_pids
    high_pids=$(paste -sd, "$data_dir/high_frequency_pids.txt" 2>/dev/null) || true
    low_pids=$(paste -sd, "$data_dir/low_frequency_pids.txt" 2>/dev/null) || true

    for i in $(seq 0 $((n - 1))); do
        local exp_num="${sorted_exps[$i]}"
        local start="${start_ts[$i]}"

        # End boundary: start of next experiment or far future for last
        local end
        if [[ $((i + 1)) -lt $n ]]; then
            end="${start_ts[$((i + 1))]}"
        else
            end=9999999999
        fi

        echo "[$(jq \
            --argjson s "$start" \
            --argjson e "$end" \
            --argjson high "[$high_pids]" \
            --argjson low "[$low_pids]" \
            '
            select(.host.timestamp >= $s and .host.timestamp < $e)
            | {
                timestamp: .host.timestamp,
                high_frequency_consumption: ([.consumers[] |
                  select(.pid as $p | $high | index($p)) | .consumption] | .[0] // null),
                low_frequency_consumption:  ([.consumers[] |
                  select(.pid as $p | $low  | index($p)) | .consumption] | .[0] // null),
                high_core_times_proportions: ([.consumers[] |
                  select(.pid as $p | $high | index($p)) | .core_times.proportion] | .[0] // null),
                low_core_times_proportions:  ([.consumers[] |
                  select(.pid as $p | $low  | index($p)) | .core_times.proportion] | .[0] // null)
            }
            ' "$data_dir/energy.json" 2>/dev/null | sed '$!s/}$/},/g')]" > "$data_dir/consumers/${exp_num}.json"

        echo "  → consumers/${exp_num}.json ($(jq length "$data_dir/consumers/${exp_num}.json" 2>/dev/null || echo "0") records)"
    done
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
    > ./data/high_frequency_pids.txt
    > ./data/low_frequency_pids.txt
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

    echo "=== DVFS Multi-Run Experiment ${experiment_index} ==="

    for cpu in "${IDLE_CPU_ARRAY[@]}" "$DVFS_HIGH_CPU"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    local max_freq max_freq_mhz
    max_freq=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/cpuinfo_max_freq")
    max_freq_mhz=$(( max_freq / 1000 ))
    local half_freq_mhz=$(( max_freq_mhz / 2 ))

    echo "Starting long-lived stressors..."
    local high_pid
    local low_pid

    taskset -c "${DVFS_HIGH_CPU}" \
    ./stress-ng -c 1 -t 3600 --taskset "${DVFS_HIGH_CPU}" --cpu-method prime -q &
    local high_parent_pid=$!
    _record_stressor_pid "high_frequency_pids" "$DVFS_HIGH_CPU"
    high_pid=$(tail -1 ./data/high_frequency_pids.txt)
    echo "Process with high frequency saved: pid=$high_pid, parent=$high_parent_pid"

    taskset -c "${DVFS_LOW_CPU}" \
    ./stress-ng -c 1 -t 3600 --taskset "${DVFS_LOW_CPU}" --cpu-method prime -q &
    local low_parent_pid=$!
    _record_stressor_pid "low_frequency_pids" "$DVFS_LOW_CPU"
    low_pid=$(tail -1 ./data/low_frequency_pids.txt)
    echo "Process with low frequency saved: pid=$low_pid, parent=$low_parent_pid"

    sleep "$(( DVFS_PRE_SCAPHANDRE - 2 * PID_RETRIEVAL ))"


    pgrep -a stress-ng

    # Ensure both stressors are running (first experiment: already running;
    # subsequent: reanimate from prior experiment's SIGSTOP)
    kill -CONT "$high_pid" "$low_pid" 2>/dev/null || true

    local TS_START
    TS_START=$(date +%s)
    echo "  [0] Registration baseline (${SETTLE}×8 = $(( SETTLE * 8 ))s)..."
    sleep "$(( SETTLE * 8 ))"

    # End of registration: stop both stressors
    kill -STOP "$high_pid" "$low_pid"

    local row=""
    local run_i

    for run_i in $(seq 1 "$DVFS_RUNS"); do
        echo "  --- Run ${run_i}/${DVFS_RUNS} ---"

        # ── Phase 1: high frequency stressor on DVFS_HIGH_CPU
        echo "  [${run_i}.1] High freq ${max_freq_mhz} MHz, CPU ${DVFS_HIGH_CPU} (${SETTLE}s)"
        cpupower -c "$DVFS_HIGH_CPU" idle-set -D 0 2>/dev/null || true
        cpupower frequency-set -g userspace -u "${max_freq_mhz}MHz" -d "${max_freq_mhz}MHz" >/dev/null
        local TS_STRESSOR_1
        TS_STRESSOR_1=$(date +%s)
        kill -CONT "$high_pid"
        sleep "$SETTLE"
        kill -STOP "$high_pid"
        cpupower -c "$DVFS_HIGH_CPU" idle-set --enable-all 2>/dev/null || true
        local TS_STOPPED_1
        TS_STOPPED_1=$(date +%s)

        row="${row}${TS_STRESSOR_1},${TS_STOPPED_1},"

        # ── Inter-phase idle
        echo "  [${run_i}.2] Idle (${SETTLE}s)..."
        sleep "${SETTLE}"

        # ── Phase 2: half frequency stressor on DVFS_LOW_CPU
        echo "  [${run_i}.3] Low freq ${half_freq_mhz} MHz, CPU ${DVFS_LOW_CPU} ($(( SETTLE * 2 ))s)"
        cpupower -c "$DVFS_LOW_CPU" idle-set -D 0 2>/dev/null || true
        cpupower frequency-set -g userspace -u "${half_freq_mhz}MHz" -d "${half_freq_mhz}MHz" >/dev/null
        local TS_STRESSOR_2
        TS_STRESSOR_2=$(date +%s)
        kill -CONT "$low_pid"
        sleep "$(( SETTLE * 2 ))"
        kill -STOP "$low_pid"
        cpupower -c "$DVFS_LOW_CPU" idle-set --enable-all 2>/dev/null || true
        local TS_STOPPED_2
        TS_STOPPED_2=$(date +%s)

        local TS_END_RUN
        TS_END_RUN=$(date +%s)

        row="${row}${TS_STRESSOR_2},${TS_STOPPED_2},${TS_END_RUN},"
    done

    row="${row%,}"

    echo "${TS_START},${row}" >> ./data/timestamps.csv

    # Cleanup long-lived stressors after all experiments
    echo "Killing parent_high=$high_parent_pid high=$high_pid parent_low=$low_parent_pid low=$low_pid"
    kill -CONT "$high_pid" "$low_pid"
    kill "$high_pid" "$low_pid" "$high_parent_pid" "$low_parent_pid" 2>/dev/null || true
    wait "$high_parent_pid" "$low_parent_pid" 2>/dev/null  || true

    echo "  DVFS Multi-Run Experiment ${experiment_index} done."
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

    # PID-matched consumer plot (for multi-run mode)
    if [[ "$mode" != "energy-diff" ]]; then
        local consumers_dir="$data_dir/consumers"
        if [[ -d "$consumers_dir" ]] && ls "$consumers_dir"/*.json &>/dev/null 2>/dev/null; then
            venv/bin/python scripts/plot.py \
                --data-dir "$data_dir" \
                --input-dir "$consumers_dir" \
                --metrics high_frequency_consumption,low_frequency_consumption \
                --output "$data_dir/consumption_high_low.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
        fi
    fi

    # Mode-specific plot
    if [[ "$mode" == "energy-diff" ]]; then
        venv/bin/python scripts/dvfs_plot.py energy-diff \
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
             consumption_overhead.png consumption_core_domain.png experiment_results.png \
             consumption_high_low.png; do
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
    for tag in "${TAGS[@]}"; do
        base="dvfs/data/${SYSTEM}/${tag}"
        [[ -d "$base" ]] || continue
        for mode_dir in "$base"/*/; do
            [[ -d "$mode_dir" ]] || continue
            mode=$(basename "$mode_dir")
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
    echo "  DVFS Validation — ${N} experiment(s) × ${DVFS_RUNS} runs, ${#TAGS[@]} tags"
    printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
    echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}  |  Runs per exp: ${DVFS_RUNS}"
    echo "  Timings: SETTLE=${SETTLE}s  WARMUP=${WARMUP_DURATION}s"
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

    timeout=$(_compute_timeout)
    echo "Starting energy measurement tool (timeout=${timeout}s)..."
    if [[ "$_mode" == "validation" ]]; then
        samp_interval=$(( SETTLE * 4 ))
        ./bin/scaphandre -vvvv json -s "${samp_interval}" -t "${timeout}" \
            --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    else
        ./bin/scaphandre -vvvv json -t "${timeout}" \
            --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    fi
    scaphandre_pid=$!
    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    sleep 2

    # CSV header (dynamic for multi-run, fixed for energy-diff)
    if [[ "$_mode" == "energy-diff" ]]; then
        echo "start,stressor_1,stopped_1,stressor_2,stopped_2,end" > ./data/timestamps.csv
    else
        header="start"
        for run_i in $(seq 1 "$DVFS_RUNS"); do
            header="${header},stressor_1_run_${run_i},stopped_1_run_${run_i},stressor_2_run_${run_i},stopped_2_run_${run_i},end_run_${run_i}"
        done
        echo "$header" > ./data/timestamps.csv
    fi

    if [[ "$_mode" == "energy-diff" ]]; then
        for i in $(seq 1 "$N"); do
            _run_experiment_energy_diff "$i"
        done
    else
        for i in $(seq 1 "$N"); do
            _run_experiment_validation "$i" "$high_pid" "$low_pid"
        done
    fi

    echo "Waiting for scaphandre to finish..."
    wait "$scaphandre_pid" 2>/dev/null || true
    kill -0 "$scaphandre_pid" 2>/dev/null && kill -9 "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    [[ "$_mode" != "energy-diff" ]] && _extract_dvfs_consumers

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
