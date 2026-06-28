#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# test.sh — Single Scaphandre version test script
#
# Usage:
#   ./test.sh [N]   Run N experiments (default: 1)
#
# All configuration is read from .env (copy .env.example and configure per
# system). Required variables:
#   WORKLOAD_CPU   — single logical CPU for the stressor (isolcpus target)
#   IDLE_CPUS      — comma-separated logical CPUs to hold idle (C-state targets)
#   IRQ_CPU        — single logical CPU to receive all pinned IRQs
#
# Timing variables (set in .env, defaults below):
#   PRE_STRESS     — idle observation before stressor starts, also used as
#                    POST_STRESS after stressor is killed (seconds)
#   OBSERVATION    — duration of each of the three in-stress observation
#                    windows: post-start, post-C-state-disable,
#                    post-C-state-enable (seconds)
#                    STRESS_DURATION is derived as OBSERVATION * 3.
#   WARMUP_DURATION — CPU warm-up before experiments begin (seconds)
#   FREQUENCY      — locked frequency for workload core (MHz)
#
# Per-experiment timeline:
#
#   |<-- PRE_STRESS -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- PRE_STRESS -->|
#   idle               stressor starts     C-states OFF        C-states ON         stressor killed    idle
#
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── Derived (do not set in .env) ─────────────────────────────────────────────
# STRESS_DURATION = OBSERVATION * 3  (computed after .env load)

# ─── Load topology and timing from .env ──────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || {
        echo "ERROR: .env not found."
        echo "  Copy .env.example to .env and configure for this system."
        exit 1
    }
    # shellcheck source=/dev/null
    source "$env_file"

    for var in WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done

    STRESS_DURATION=$(( OBSERVATION * 3 ))
    _parse_idle_cpus

    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]     || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    if [[ "$IRQ_CPU" == "$WORKLOAD_CPU" ]]; then
        echo "ERROR: IRQ_CPU ($IRQ_CPU) and WORKLOAD_CPU ($WORKLOAD_CPU) cannot be the same core."
        exit 1
    fi

    [[ "$FREQUENCY" =~ ^[0-9]+$ ]] || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    _compute_masks
    _read_hw_freq "$WORKLOAD_CPU"
}

# ─── Functions ────────────────────────────────────────────────────────────────

_estimate_minutes() {
    local n=$1
    # Per experiment: PRE_STRESS + STRESS_DURATION + PRE_STRESS
    # (PRE_STRESS is reused as POST_STRESS; no inter-experiment sleep)
    local per_exp=$(( PRE_STRESS + STRESS_DURATION + PRE_STRESS ))
    local total=$(( WARMUP_DURATION + n * per_exp ))
    echo $(( total / 60 ))
}

_compute_timeout() {
    echo $(( 2 + N * ( PRE_STRESS + OBSERVATION * 3 + PRE_STRESS ) + 30 ))
}

_check_prerequisites() {
    _check_isolcpus
    _check_governor
    [[ -f "bin/scaphandre" ]] || { echo "ERROR: bin/scaphandre not found."; exit 1; }
}

_init_dirs() {
    mkdir -p ./data/consumer ./data/socket ./data/host ./data/overhead

    echo "Cleaning up timestamp files and energy data..."
    printf 'start,stressor,disabled,enabled,stopped,post_stop\n' > ./data/timestamps.csv
    > ./data/energy.json
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

_run_experiment() {
    local experiment_index=$1

    echo "=== Experiment ${experiment_index} ==="

    # ── Window 0: pre-stressor idle baseline ─────────────────────────────────
    local TS_START
    TS_START=$(date +%s)
    echo "  [1/5] Pre-stress idle observation (${PRE_STRESS}s)..."
    sleep "${PRE_STRESS}"

    # ── Window 1: stressor running, C-states untouched ───────────────────────
    echo "  [2/5] Launching stressor on CPU ${WORKLOAD_CPU}, observing (${OBSERVATION}s)..."
    local TS_STRESSOR
    TS_STRESSOR=$(date +%s)
    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "${STRESS_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid=$!
    sleep "${OBSERVATION}"

    # ── Window 2: C-states disabled on idle cores ─────────────────────────────
    echo "  [3/5] Disabling C-states on idle cores (${IDLE_CPU_ARRAY[*]}), observing (${OBSERVATION}s)..."
    local TS_DISABLED
    TS_DISABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
    sleep "${OBSERVATION}"

    # ── Window 3: C-states re-enabled ────────────────────────────────────────
    echo "  [4/5] Re-enabling C-states, observing (${OBSERVATION}s)..."
    local TS_ENABLED
    TS_ENABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    sleep "${OBSERVATION}"

    # ── Kill stressor, observe return to idle ────────────────────────────────
    echo "  [5/5] Stopping stressor, observing post-stress idle (${PRE_STRESS}s)..."
    kill "$stress_pid" 2>/dev/null || true
    wait "$stress_pid" 2>/dev/null || true
    local TS_STOPPED
    TS_STOPPED=$(date +%s)
    sleep "${PRE_STRESS}"
    local TS_POST_STOP
    TS_POST_STOP=$(date +%s)

    printf '%s,%s,%s,%s,%s,%s\n' \
        "$TS_START" "$TS_STRESSOR" "$TS_DISABLED" "$TS_ENABLED" "$TS_STOPPED" "$TS_POST_STOP" \
        >> ./data/timestamps.csv

    echo "  Experiment ${experiment_index} done."
}

_run_plots() {
    local extra_args=("$@")
    echo "=== Generating plots ==="
    local data_dir="data"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/socket" \
        --metrics consumption,activation,idle,background \
        --output "$data_dir/consumption_socket.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/socket" \
        --metrics core_domain_consumption,core_domain_background \
        --output "$data_dir/consumption_core_domain.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/consumer" \
        --metrics consumption \
        --output "$data_dir/consumption_consumer.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/host" \
        --metrics consumption,activation,idle,background \
        --output "$data_dir/consumption_host.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/overhead" \
        --metrics consumption \
        --output "$data_dir/consumption_overhead.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/expected" \
        --metrics expected,consumption \
        --output "$data_dir/consumption_expected.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    for core_dir in "$data_dir/cores/"/*/; do
        [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics consumption \
            --output "$core_dir/consumption.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics proportion \
            --output "$core_dir/proportion.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics coefficient \
            --output "$core_dir/coefficient.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics coefficient_diff,power_change_microwatts \
            --output "$core_dir/coef_diff_vs_power_change.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics proportion_ratio \
            --y-label "Ratio" \
            --output "$core_dir/proportion_ratio.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    if [[ -d "$data_dir/cores/agg" ]]; then
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$data_dir/cores/agg" \
            --metrics avg_proportion_ratio \
            --y-label "Ratio" \
            --output "$data_dir/cores/agg/avg_proportion_ratio.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
    if [[ -d "$data_dir/cores_sum" ]]; then
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$data_dir/cores_sum" \
            --metrics cores_sum,reference \
            --output "$data_dir/consumption_cores_sum.png" \
            "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    fi
    echo "Plots done. Results in ./data/"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    _run_plots "$@"
    [[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" data/
    exit 0
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 [N]  or  $0 plot [plot-args]"
    exit 1
fi

ESTIMATED=$(_estimate_minutes "$N")

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Scaphandre Test — ${N} experiment(s)"
printf "  Estimated total time: ~%d minutes\n" "$ESTIMATED"
echo "  CPU topology: WORKLOAD=${WORKLOAD_CPU}  IDLE=${IDLE_CPU_ARRAY[*]}  IRQ_SINK=${IRQ_CPU}"
echo "  Frequency: ${FREQUENCY} MHz (restore range: ${HW_FREQ_MIN_MHZ}–${HW_FREQ_MAX_MHZ} MHz)"
echo "  Timings: PRE_STRESS=${PRE_STRESS}s  OBSERVATION=${OBSERVATION}s  STRESS_DURATION=${STRESS_DURATION}s (derived)  WARMUP=${WARMUP_DURATION}s"
echo "  Per-experiment timeline:"
echo "    PRE_STRESS(${PRE_STRESS}s) → stressor → OBSERVATION(${OBSERVATION}s) → C-states OFF → OBSERVATION(${OBSERVATION}s) → C-states ON → OBSERVATION(${OBSERVATION}s) → stressor killed → PRE_STRESS(${PRE_STRESS}s)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

_check_prerequisites
_reduce_noise

echo "Initializing structure..."
_init_dirs

# _warmup

timeout=$(_compute_timeout)
echo "Starting energy measurement tool (timeout=${timeout}s)..."
./bin/scaphandre -vvvv json -t "${timeout}" \
    --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
scaphandre_pid=$!
echo "Scaphandre started with PID: ${scaphandre_pid}. Initializing 2s..."
sleep 2

for i in $(seq 1 "$N"); do
    _run_experiment "$i"
done

echo "Waiting for scaphandre to finish..."
wait "$scaphandre_pid" 2>/dev/null || true
kill -0 "$scaphandre_pid" 2>/dev/null && kill -9 "$scaphandre_pid" 2>/dev/null || true
wait "$scaphandre_pid" 2>/dev/null || true

echo "All experiments complete. Extracting data..."
./extract.sh --expected --agg --validate

_restore_noise

_run_plots

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" data/

echo ""
echo "Done. Results in ./data/"
echo "Re-plot anytime:  ./test.sh plot [extra-args]"
