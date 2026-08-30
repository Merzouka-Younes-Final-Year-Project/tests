#!/bin/bash
# set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# contention.sh — Contention resilience experiments
#
# Validates that the model correctly handles power perturbations caused by
# co-runners and C-state transitions on unrelated cores.
#
# Usage:
#   ./contention.sh <N>          Run N experiments per tag (full pipeline)
#   ./contention.sh plot [ARGS]  Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM            — hardware identifier, used in output paths
#   WORKLOAD_CPU      — fallback default for CONTENTION_WORKLOAD_CPU
#   IDLE_CPUS         — idle CPU list
#   IRQ_CPU           — IRQ sink CPU
#
# Optional .env variables (defaults to WORKLOAD_CPU / TARGET_CPU):
#   CONTENTION_WORKLOAD_CPU — CPU for the steady background stressor
#   CONTENTION_TARGET_CPU   — CPU for the bursty stressor (power surge)
#
# CONTENTION_TARGET_ADJACENT is auto-detected from thread_siblings_list of
# CONTENTION_TARGET_CPU.
#
# Timing variables (set in .env, defaults below):
#   SETTLE            — per-phase duration (default: 30)
#   WARMUP_DURATION   — warm-up before experiments (default: 300)
#
# Validation: CONTENTION_WORKLOAD_CPU and CONTENTION_TARGET_CPU must be on
# physically different cores (different core_id in sysfs).
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── Contention-specific defaults ────────────────────────────────────────────
SETTLE=30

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
    v_test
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

    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]      || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    [[ "$IRQ_CPU" != "$WORKLOAD_CPU" ]] || {
        echo "ERROR: IRQ_CPU ($IRQ_CPU) and WORKLOAD_CPU ($WORKLOAD_CPU) cannot be the same core."
        exit 1
    }

    [[ "$FREQUENCY" =~ ^[0-9]+$ ]] || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    _compute_masks
    _read_hw_freq "$WORKLOAD_CPU"

    CONTENTION_WORKLOAD_CPU="${CONTENTION_WORKLOAD_CPU:-$WORKLOAD_CPU}"
    CONTENTION_TARGET_CPU="${CONTENTION_TARGET_CPU:-${TARGET_CPU:-}}"
    CONTENTION_MASK="${CONTENTION_MASK:-11}"
    if [[ -z "$CONTENTION_TARGET_CPU" ]]; then
        echo "ERROR: CONTENTION_TARGET_CPU (or TARGET_CPU) is not set in .env"
        exit 1
    fi

    # Validate both CPUs are distinct
    if [[ "$CONTENTION_WORKLOAD_CPU" == "$CONTENTION_TARGET_CPU" ]]; then
        echo "ERROR: CONTENTION_WORKLOAD_CPU and CONTENTION_TARGET_CPU must be different CPUs."
        exit 1
    fi

    # Validate they are on physically different cores
    local wl_core_id tgt_core_id
    wl_core_id=$(cat "/sys/devices/system/cpu/cpu${CONTENTION_WORKLOAD_CPU}/topology/core_id" 2>/dev/null) || {
        echo "ERROR: Cannot read core_id for CPU ${CONTENTION_WORKLOAD_CPU}."; exit 1
    }
    tgt_core_id=$(cat "/sys/devices/system/cpu/cpu${CONTENTION_TARGET_CPU}/topology/core_id" 2>/dev/null) || {
        echo "ERROR: Cannot read core_id for CPU ${CONTENTION_TARGET_CPU}."; exit 1
    }
    local wl_phys_pkg tgt_phys_pkg
    wl_phys_pkg=$(cat "/sys/devices/system/cpu/cpu${CONTENTION_WORKLOAD_CPU}/topology/physical_package_id" 2>/dev/null) || wl_phys_pkg=0
    tgt_phys_pkg=$(cat "/sys/devices/system/cpu/cpu${CONTENTION_TARGET_CPU}/topology/physical_package_id" 2>/dev/null) || tgt_phys_pkg=0

    if [[ "$wl_phys_pkg" == "$tgt_phys_pkg" && "$wl_core_id" == "$tgt_core_id" ]]; then
        echo "ERROR: CONTENTION_WORKLOAD_CPU=$CONTENTION_WORKLOAD_CPU and"
        echo "  CONTENTION_TARGET_CPU=$CONTENTION_TARGET_CPU are on the same physical core"
        echo "  (package=$wl_phys_pkg, core=$wl_core_id). They must be on different physical cores."
        exit 1
    fi

    # Auto-detect adjacent SMT sibling of target (to also leave uncapped)
    local siblings
    siblings=$(cat "/sys/devices/system/cpu/cpu${CONTENTION_TARGET_CPU}/topology/thread_siblings_list" 2>/dev/null || true)
    if [[ -z "$siblings" ]]; then
        echo "ERROR: Cannot read thread_siblings_list for CPU ${CONTENTION_TARGET_CPU}."
        exit 1
    fi
    CONTENTION_TARGET_ADJACENT=$(echo "$siblings" | tr ',' '\n' | grep -v "^${CONTENTION_TARGET_CPU}$" | head -1)
    if [[ -z "$CONTENTION_TARGET_ADJACENT" ]]; then
        echo "WARNING: CPU ${CONTENTION_TARGET_CPU} has no SMT sibling."
        CONTENTION_TARGET_ADJACENT="$CONTENTION_TARGET_CPU"
    fi
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    # Each experiment: settle (SETTLE) × 4 phases + pre-settle before start
    local per_experiment=$(( SETTLE + SETTLE * 2 + SETTLE * 2 ))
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

    _contention_orig_commit=$(git -C "$scaphandre_dir" rev-parse HEAD)
    _contention_orig_branch=$(git -C "$scaphandre_dir" symbolic-ref --short HEAD 2>/dev/null || echo "")

    _contention_restore_repo() {
        if [[ -n "$_contention_orig_branch" ]]; then
            git -C "$scaphandre_dir" checkout "$_contention_orig_branch" 2>/dev/null || true
        else
            git -C "$scaphandre_dir" checkout main 2>/dev/null || git -C "$scaphandre_dir" checkout master 2>/dev/null || true
        fi
    }
    trap _contention_restore_repo EXIT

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
    _contention_restore_repo
}

_compute_timeout() {
    # Pre-settle + 4 phases × SETTLE + buffer
    echo $(( 2 + N * ( SETTLE + SETTLE * 2 + SETTLE * 2 ) + 30 ))
}

_extract_contention_consumers() {
    local data_dir="./data"

    echo "Extracting contention consumers..."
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
    local wl_pids tgt_pids
    wl_pids=$(paste -sd, "$data_dir/workload_pids.txt" 2>/dev/null) || true
    tgt_pids=$(paste -sd, "$data_dir/target_pids.txt" 2>/dev/null) || true

    for i in $(seq 0 $((n - 1))); do
        local exp_num="${sorted_exps[$i]}"
        local start="${start_ts[$i]}"

        local end
        if [[ $((i + 1)) -lt $n ]]; then
            end="${start_ts[$((i + 1))]}"
        else
            end=9999999999
        fi

        echo "[$(jq \
            --argjson s "$start" \
            --argjson e "$end" \
            --argjson wl "[$wl_pids]" \
            --argjson tgt "[$tgt_pids]" \
            '
            select(.host.timestamp >= $s and .host.timestamp < $e)
            | .consumers as $all
            | {
                ts: .host.timestamp,
                w:  ([$all[] | select(.pid as $p | $wl  | index($p)) | .consumption] | .[0]),
                t:  ([$all[] | select(.pid as $p | $tgt | index($p)) | .consumption] | .[0]),
                wt: ([$all[] | select(.pid as $p | $wl  | index($p)) | .core_times.proportion] | .[0]),
                tt: ([$all[] | select(.pid as $p | $tgt | index($p)) | .core_times.proportion] | .[0])
              }
            | {
                timestamp: .ts,
                workload_consumption: .w,
                target_consumption: .t,
                workload_core_times_proportions: .wt,
                target_core_times_proportions: .tt
              }
            ' "$data_dir/energy.json" 2>/dev/null | sed '$!s/}$/},/g')]" > "$data_dir/consumers/${exp_num}.json"

        echo "  → consumers/${exp_num}.json ($(jq length "$data_dir/consumers/${exp_num}.json" 2>/dev/null || echo "0") records)"
    done
}

_init_dirs() {
    mkdir -p ./data/consumer ./data/socket ./data/host ./data/overhead

    echo "Cleaning up timestamp files and energy data..."
    > ./data/energy.json
    > ./data/workload_pids.txt
    > ./data/target_pids.txt
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

# ── Noise reduction helpers ────────────────────────────────────────────────────

_offline_adjacent() {
    local cpu=$CONTENTION_TARGET_ADJACENT
    if [[ "$(cat "/sys/devices/system/cpu/cpu${cpu}/online" 2>/dev/null)" == "1" ]]; then
        echo 0 | sudo tee "/sys/devices/system/cpu/cpu${cpu}/online" > /dev/null 2>&1 || true
    fi
}

_online_adjacent() {
    local cpu=$CONTENTION_TARGET_ADJACENT
    echo 1 | sudo tee "/sys/devices/system/cpu/cpu${cpu}/online" > /dev/null 2>&1 || true
}

_freeze_cgroups() {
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
}

_run_experiment() {
    local experiment_index=$1

    echo "=== Contention Experiment ${experiment_index} ==="

    # ── Phase 0: Start workload stressor and settle ───────────────────────────
    echo "  [0] Starting workload stressor on CPU ${CONTENTION_WORKLOAD_CPU} (${SETTLE}s settle)..."
    taskset -c 0 \
        ./stress-ng \
        -c 1 -t 3600 --taskset "${CONTENTION_WORKLOAD_CPU}" --cpu-method prime -q &
    _record_stressor_pid "workload_pids" "$CONTENTION_WORKLOAD_CPU"
    local workload_ppid=$!
    local workload_pid=$(tail -1 "./data/workload_pids.txt")
    echo "  Saved Workload PID: pid=$workload_pid, parent=$workload_ppid"


    local TS_START
    TS_START=$(date +%s)
    echo "  [1] Baseline: workload running alone (${SETTLE}s)..."

    # ── Phase 1: Workload alone (baseline) ─────────────────────────────────────
    sleep "${SETTLE}"

    # ── Phase 2: Start target stressor (contention) ───────────────────────────
    echo "  [2] Configuring target CPU ${CONTENTION_TARGET_CPU} (full range, idle disabled)..."
    cpupower -c "$CONTENTION_TARGET_CPU" idle-set -D 0 2>/dev/null || true
    local TS_START_TARGET
    TS_START_TARGET=$(date +%s)

    echo "  [2] Starting target stressor on CPU ${CONTENTION_TARGET_CPU} (${SETTLE}s)..."
    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( SETTLE + 2 ))s" --taskset "${CONTENTION_TARGET_CPU}" --cpu-method prime -q &
    _record_stressor_pid "target_pids" "$CONTENTION_TARGET_CPU"
    local target_ppid=$!
    local target_pid=$(tail -1 "./data/target_pids.txt")
    echo "  Saved Target PID: pid=$target_pid, parent=$target_ppid"

    sleep "$(( SETTLE * 2 ))"

    # ── Phase 3: Stop target stressor, enable C-states ────────────────────────
    echo "  [3] Stopping target stressor, enabling C-states for CPU ${CONTENTION_TARGET_CPU}..."
    kill "$target_pid" "$target_ppid" || true
    _wait_stressor_wrapper "$target_ppid" "$(( SETTLE + 2 + 15 ))" || true
    cpupower -c "$CONTENTION_TARGET_CPU" idle-set --enable-all 2>/dev/null || true
    local TS_STOPPED_TARGET
    TS_STOPPED_TARGET=$(date +%s)

    sleep "$(( SETTLE * 2 ))"

    # ── Phase 4: Stop workload stressor ───────────────────────────────────────
    echo "  [4] Stopping workload stressor on CPU ${CONTENTION_WORKLOAD_CPU}..."
    local TS_STOPPED_WORKLOAD
    TS_STOPPED_WORKLOAD=$(date +%s)

    kill "$workload_pid" "$workload_ppid" || true
    _wait_stressor_wrapper "$workload_ppid" 30 || true

    local TS_END
    TS_END=$(date +%s)

    # ── Write timestamps CSV row ──────────────────────────────────────────────
    echo "${TS_START},${TS_START_TARGET},${TS_STOPPED_TARGET},${TS_STOPPED_WORKLOAD},${TS_END}" >> ./data/timestamps.csv


    echo "  Contention Experiment ${experiment_index} done."
}

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="contention/data/${SYSTEM}/${tag}"
    [[ -d "$data_dir" ]] || { echo "  No data for $tag, skipping plots."; return; }
    echo "  Plotting $tag..."
    for metric in socket host; do
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/$metric" \
            --metrics consumption,activation,idle,background \
            --output "$data_dir/consumption_${metric}.png" \
            --y-label "Power (µW)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/socket" \
        --metrics core_domain_consumption,core_domain_background \
        --output "$data_dir/consumption_core_domain.png" \
        --y-label "Power (µW)" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    for metric in consumer overhead; do
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/$metric" \
            --metrics consumption \
            --output "$data_dir/consumption_${metric}.png" \
            --y-label "Power (µW)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    for core_dir in "$data_dir/cores/"/*/; do
        [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics consumption \
            --output "$core_dir/consumption.png" \
            --y-label "Power (µW)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/cores_sum" \
        --metrics cores_sum,reference \
        --output "$data_dir/consumption_cores_sum.png" \
        --y-label "Power (µW)" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true

    # PID-matched consumer plot
    local consumers_dir="$data_dir/consumers"
    if [[ -d "$consumers_dir" ]] && ls "$consumers_dir"/*.json &>/dev/null 2>/dev/null; then
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$consumers_dir" \
            --metrics workload_consumption,target_consumption \
            --output "$data_dir/experiment_results.png" \
            --y-label "Power (µW)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
}

_curate_graphs() {
    local tag=$1
    local src="contention/data/${SYSTEM}/${tag}"
    local dst="contention/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_socket.png consumption_consumer.png consumption_overhead.png consumption_core_domain.png experiment_results.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
    for metric in consumption; do
        local wl_plot="$src/cores/${CONTENTION_WORKLOAD_CPU}/${metric}.png"
        [[ -f "$wl_plot" ]] && cp "$wl_plot" "${dst}/${metric}_core_workload_${CONTENTION_WORKLOAD_CPU}.png"
        local tgt_plot="$src/cores/${CONTENTION_TARGET_CPU}/${metric}.png"
        [[ -f "$tgt_plot" ]] && cp "$tgt_plot" "${dst}/${metric}_core_target_${CONTENTION_TARGET_CPU}.png"
        local idle_core="${IDLE_CPU_ARRAY[0]}"
        local idle_plot="$src/cores/${idle_core}/${metric}.png"
        [[ -f "$idle_plot" ]] && cp "$idle_plot" "${dst}/${metric}_core_idle_${idle_core}.png"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="contention/data/${SYSTEM}/${tag}"
    local results_dir="contention/results/${SYSTEM}/${tag}"
    [[ -d "$data_dir/consumers" ]] || return 0
    mkdir -p "$results_dir"

    echo "  Computing start error..."
    venv/bin/python scripts/report_error.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/consumers" \
        --split-column start_target \
        --before-column start \
        --after-column stopped_target \
        --field workload_consumption \
        --metric all > "$results_dir/start_error" 2>&1 || true
    echo "  → Start error saved to $results_dir/start_error"

    echo "  Computing stop error..."
    venv/bin/python scripts/report_error.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/consumers" \
        --split-column stopped_target \
        --before-column start_target \
        --after-column stopped_workload \
        --field workload_consumption \
        --metric all > "$results_dir/stop_error" 2>&1 || true
    echo "  → Stop error saved to $results_dir/stop_error"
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
_archive_all_existing "contention"

_check_governor
_check_isolcpus

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Contention Resilience — ${N} experiment(s) per tag, ${#TAGS[@]} tags"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload: ${CONTENTION_WORKLOAD_CPU}  |  Target: ${CONTENTION_TARGET_CPU}  |  Target Adjacent: ${CONTENTION_TARGET_ADJACENT}"
echo "  Timings: SETTLE=${SETTLE}s  WARMUP=${WARMUP_DURATION}s"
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

    # Set ondemand governor and cap all cores to minimum frequency
    # except target CPU and its adjacent SMT sibling
    echo "  Setting ondemand governor, capping all cores to freq $(( HW_FREQ_MIN_MHZ ))MHz, disabling C-states across the system..."
    cpupower frequency-set -g ondemand -u "$(( HW_FREQ_MIN_MHZ ))MHz" -d "$(( HW_FREQ_MIN_MHZ ))MHz"
    cpupower idle-set -D 0 2>/dev/null || true

    echo "  Exempting target cpu and adjacent cpu from frequency and C-state policy"
    cpupower -c "$CONTENTION_TARGET_CPU" frequency-set \
        -u "${HW_FREQ_MAX_MHZ}MHz" -d "${HW_FREQ_MIN_MHZ}MHz"
    cpupower -c "$CONTENTION_TARGET_CPU" idle-set --enable-all 0 2>/dev/null || true

    if [[ "$CONTENTION_TARGET_ADJACENT" != "$CONTENTION_TARGET_CPU" ]]; then
        cpupower -c "$CONTENTION_TARGET_ADJACENT" frequency-set \
            -u "${HW_FREQ_MAX_MHZ}MHz" -d "${HW_FREQ_MIN_MHZ}MHz"
        cpupower -c "$CONTENTION_TARGET_ADJACENT" idle-set --enable-all 0 2>/dev/null || true
    fi
    _offline_adjacent

    # Restrict device workqueues to housekeeping CPUs (0,4) to avoid kworker noise
    scsi_mask=$(cat /sys/bus/workqueue/devices/scsi_tmf_*/cpumask)
    writeback_mask=$(cat /sys/bus/workqueue/devices/writeback/cpumask)
    for wq in /sys/bus/workqueue/devices/scsi_tmf_*/cpumask \
              /sys/bus/workqueue/devices/writeback/cpumask; do
        echo $CONTENTION_MASK | sudo tee "$wq" > /dev/null 2>&1 || true
    done

    _warmup

    timeout=$(_compute_timeout)
    echo "Starting energy measurement tool (timeout=${timeout}s)..."
    ./bin/scaphandre -vvvv json -t "${timeout}" \
        --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    scaphandre_pid=$!
    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    sleep 2

    echo "start,start_target,stopped_target,stopped_workload,end" > ./data/timestamps.csv

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    echo "Waiting for scaphandre to finish..."
    wait "$scaphandre_pid" 2>/dev/null || true
    kill -0 "$scaphandre_pid" 2>/dev/null && kill -9 "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    _extract_contention_consumers

    _thaw_cgroups
    _cleanup_stress_cgroup

    local_data="contention/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"


    echo "  Resetting Mask..."
    echo $scsi_mask | sudo tee /sys/bus/workqueue/devices/scsi_tmf_*/cpumask
    echo $writeback_mask | sudo tee /sys/bus/workqueue/devices/writeback/cpumask

    _online_adjacent
    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in contention/results/${SYSTEM}/${tag}/"
done

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" contention/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./contention.sh plot [extra-args]"
