#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# smt.sh — SMT validation experiments
#
# Usage:
#   ./smt.sh <N>          Run N experiments per tag (full pipeline)
#   ./smt.sh plot [ARGS]  Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM         — hardware identifier, used in output paths
#   WORKLOAD_CPU   — core index of stressor
#   IDLE_CPUS      — idle CPU list
#   IRQ_CPU        — IRQ sink CPU
#
# Timing variables (set in .env, defaults below):
#   SMT_PRE_STRESS    — rest/idle between phases (default: 30)
#   SMT_POST_STRESS   — idle after all phases (default: 30)
#   SMT_SETTLE        — in-stress settling per phase (default: 30)
#   WARMUP_DURATION   — warm-up before experiments (default: 300)
#
# ADJACENT_CPU is auto-detected from thread_siblings_list of WORKLOAD_CPU.
# TARGET_CPU (from .env) must not equal the detected adjacent core.
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── SMT-specific defaults ────────────────────────────────────────────────────
SMT_PRE_STRESS=30
SMT_POST_STRESS=30
SMT_SETTLE=30

TAGS=(
    v_test
)

RESERVED_BIN_NAMES=(scaphandre scaphandre.bak v1 v2)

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

    [[ -n "${TARGET_CPU:-}" ]] || { echo "ERROR: TARGET_CPU is not set in .env"; exit 1; }

    # Auto-detect adjacent SMT sibling
    local siblings
    siblings=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/topology/thread_siblings_list" 2>/dev/null || true)
    if [[ -z "$siblings" ]]; then
        echo "ERROR: Cannot read thread_siblings_list for CPU ${WORKLOAD_CPU}."
        exit 1
    fi
    ADJACENT_CPU=$(echo "$siblings" | tr ',' '\n' | grep -v "^${WORKLOAD_CPU}$" | head -1)
    if [[ -z "$ADJACENT_CPU" ]]; then
        echo "ERROR: CPU ${WORKLOAD_CPU} has no SMT sibling (not a hyperthread)."
        exit 1
    fi
    if [[ "$TARGET_CPU" == "$ADJACENT_CPU" ]]; then
        echo "ERROR: TARGET_CPU (${TARGET_CPU}) is the SMT sibling of WORKLOAD_CPU."
        echo "  TARGET_CPU must be on a different physical core."
        exit 1
    fi
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    local per_experiment=$(( SMT_PRE_STRESS + SMT_SETTLE + SMT_PRE_STRESS + SMT_SETTLE + SMT_PRE_STRESS + SMT_SETTLE + SMT_POST_STRESS ))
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

    _smt_orig_commit=$(git -C "$scaphandre_dir" rev-parse HEAD)
    _smt_orig_branch=$(git -C "$scaphandre_dir" symbolic-ref --short HEAD 2>/dev/null || echo "")

    _smt_restore_repo() {
        if [[ -n "$_smt_orig_branch" ]]; then
            git -C "$scaphandre_dir" checkout "$_smt_orig_branch" 2>/dev/null || true
        else
            git -C "$scaphandre_dir" checkout main 2>/dev/null || git -C "$scaphandre_dir" checkout master 2>/dev/null || true
        fi
    }
    trap _smt_restore_repo EXIT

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
    _smt_restore_repo
}

_init_dirs() {
    mkdir -p ./data/consumer ./data/socket ./data/host ./data/overhead

    echo "Cleaning up timestamp files and energy data..."
    > ./data/energy.json
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

_run_experiment() {
    local experiment_index=$1

    echo "=== SMT Experiment ${experiment_index} ==="

    # ── Phase 1: solo on WORKLOAD_CPU ──────────────────────────────────────────
    echo "  [1] Pre-stress idle (${SMT_PRE_STRESS}s)..."
    local TS_START_1
    TS_START_1=$(date +%s)
    local TS_START
    TS_START=${TS_START_1}
    sleep "${SMT_PRE_STRESS}"

    echo "  [2] Solo stressor on CPU ${WORKLOAD_CPU} (${SMT_SETTLE}s)..."
    cpupower -c "$WORKLOAD_CPU" idle-set -D 0 2>/dev/null || true
    local TS_STRESSOR_1
    TS_STRESSOR_1=$(date +%s)
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "$(( SMT_SETTLE + 2 ))s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid_1=$!
    sleep "${SMT_SETTLE}"

    echo "  [3] Stopping solo stressor..."
    kill "$stress_pid_1" 2>/dev/null || true
    wait "$stress_pid_1" 2>/dev/null || true
    cpupower -c "$WORKLOAD_CPU" idle-set --enable-all 2>/dev/null || true
    local TS_STOP_1
    TS_STOP_1=$(date +%s)

    # ── Inter-phase rest ──────────────────────────────────────────────────────
    echo "  [4] Inter-phase rest (${SMT_PRE_STRESS}s)..."
    sleep "${SMT_PRE_STRESS}"
    local TS_START_2
    TS_START_2=$(date +%s)

    # ── Phase 2: SMT pair (WORKLOAD_CPU + ADJACENT_CPU) ──────────────────────
    echo "  [5] SMT pair stressors on CPU ${WORKLOAD_CPU} + ${ADJACENT_CPU} (${SMT_SETTLE}s)..."
    cpupower -c "$WORKLOAD_CPU" idle-set -D 0 2>/dev/null || true
    cpupower -c "$ADJACENT_CPU" idle-set -D 0 2>/dev/null || true
    local TS_STRESSOR_2
    TS_STRESSOR_2=$(date +%s)
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "$(( SMT_SETTLE + 2 ))s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid_2a=$!
    taskset -c "${ADJACENT_CPU}" \
        ./stress-ng \
        -c 1 -t "$(( SMT_SETTLE + 2 ))s" --taskset "${ADJACENT_CPU}" --cpu-method prime -q &
    local stress_pid_2b=$!
    sleep "${SMT_SETTLE}"

    echo "  [6] Stopping SMT pair stressors..."
    kill "$stress_pid_2a" "$stress_pid_2b" 2>/dev/null || true
    wait "$stress_pid_2a" "$stress_pid_2b" 2>/dev/null || true
    cpupower -c "$WORKLOAD_CPU" idle-set --enable-all 2>/dev/null || true
    cpupower -c "$ADJACENT_CPU" idle-set --enable-all 2>/dev/null || true
    local TS_STOP_2
    TS_STOP_2=$(date +%s)

    # ── Inter-phase rest ──────────────────────────────────────────────────────
    echo "  [7] Inter-phase rest (${SMT_PRE_STRESS}s)..."
    sleep "${SMT_PRE_STRESS}"
    local TS_START_3
    TS_START_3=$(date +%s)

    # ── Phase 3: separate cores (WORKLOAD_CPU + TARGET_CPU) ──────────────────
    echo "  [8] Separate cores stressors on CPU ${WORKLOAD_CPU} + ${TARGET_CPU} (${SMT_SETTLE}s)..."
    cpupower -c "$WORKLOAD_CPU" idle-set -D 0 2>/dev/null || true
    cpupower -c "$TARGET_CPU" idle-set -D 0 2>/dev/null || true
    local TS_STRESSOR_3
    TS_STRESSOR_3=$(date +%s)
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "$(( SMT_SETTLE + 2 ))s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid_3a=$!
    taskset -c "${TARGET_CPU}" \
        ./stress-ng \
        -c 1 -t "$(( SMT_SETTLE + 2 ))s" --taskset "${TARGET_CPU}" --cpu-method prime -q &
    local stress_pid_3b=$!
    sleep "${SMT_SETTLE}"

    echo "  [9] Stopping separate cores stressors..."
    kill "$stress_pid_3a" "$stress_pid_3b" 2>/dev/null || true
    wait "$stress_pid_3a" "$stress_pid_3b" 2>/dev/null || true
    cpupower -c "$WORKLOAD_CPU" idle-set --enable-all 2>/dev/null || true
    cpupower -c "$TARGET_CPU" idle-set --enable-all 2>/dev/null || true
    local TS_STOP_3
    TS_STOP_3=$(date +%s)

    # ── Post-stress idle ───────────────────────────────────────────────────────
    echo "  [10] Post-stress idle (${SMT_POST_STRESS}s)..."
    sleep "${SMT_POST_STRESS}"
    local TS_END
    TS_END=$(date +%s)

    # ── Write timestamps CSV row ──────────────────────────────────────────────
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$TS_START" "$TS_START_1" "$TS_STRESSOR_1" "$TS_STOP_1" \
        "$TS_START_2" "$TS_STRESSOR_2" "$TS_STOP_2" \
        "$TS_START_3" "$TS_STRESSOR_3" "$TS_STOP_3" \
        "$TS_END" >> ./data/timestamps.csv

    echo "  SMT Experiment ${experiment_index} done."
}

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="smt/data/${SYSTEM}/${tag}"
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

    venv/bin/python scripts/smt_compare.py \
        --data-dir "$data_dir" \
        --workload-cpu "$WORKLOAD_CPU" \
        --adjacent-cpu "$ADJACENT_CPU" \
        --target-cpu "$TARGET_CPU" \
        --output "$data_dir/experiment_results.png" \
        --experiment-output-dir "$data_dir/experiments" \
        "${extra_args[@]+"${extra_args[@]}"}"
}

_curate_graphs() {
    local tag=$1
    local src="smt/data/${SYSTEM}/${tag}"
    local dst="smt/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_socket.png consumption_consumer.png consumption_overhead.png consumption_core_domain.png experiment_results.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
    local idle_core="${IDLE_CPU_ARRAY[0]}"
    for metric in consumption; do
        local wl_plot="$src/cores/${WORKLOAD_CPU}/${metric}.png"
        [[ -f "$wl_plot" ]] && cp "$wl_plot" "${dst}/${metric}_core_${WORKLOAD_CPU}.png"
        local idle_plot="$src/cores/${idle_core}/${metric}.png"
        [[ -f "$idle_plot" ]] && cp "$idle_plot" "${dst}/${metric}_core_idle_${idle_core}.png"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="smt/data/${SYSTEM}/${tag}"
    local metrics_file="smt/results/${SYSTEM}/${tag}/metrics"
    [[ -d "$data_dir/consumer" ]] || return 0
    mkdir -p "smt/results/${SYSTEM}/${tag}"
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
_archive_all_existing "smt"

_check_governor
_check_isolcpus

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  SMT Validation — ${N} experiment(s) per tag, ${#TAGS[@]} tags"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}  |  Adjacent: ${ADJACENT_CPU}  |  Target: ${TARGET_CPU}"
echo "  Timings: PRE_STRESS=${SMT_PRE_STRESS}s  SETTLE=${SMT_SETTLE}s  POST_STRESS=${SMT_POST_STRESS}s  WARMUP=${WARMUP_DURATION}s"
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
    _init_dirs
    # _warmup

    echo "Starting energy measurement tool..."
    ./bin/scaphandre -vvvv json --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    scaphandre_pid=$!
    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    sleep 2

    echo "start,start_1,stressor_1,stop_1,start_2,stressor_2,stop_2,start_3,stressor_3,stop_3,end" > ./data/timestamps.csv

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    echo "Stopping energy measurement tool..."
    kill "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    local_data="smt/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in smt/results/${SYSTEM}/${tag}/"
done

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" smt/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./smt.sh plot [extra-args]"
