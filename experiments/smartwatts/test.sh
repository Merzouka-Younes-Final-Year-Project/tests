#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# test.sh — Single SmartWatts test script
#
# Usage:
#   ./smartwatts/test.sh [N]   Run N experiments (default: 1)
#
# All configuration is read from tests/.env. Required variables:
#   WORKLOAD_CPU   — single logical CPU for the stressor (isolcpus target)
#   IDLE_CPUS      — comma-separated logical CPUs to hold idle (C-state targets)
#   IRQ_CPU        — single logical CPU to receive all pinned IRQs
#
# Timing variables (set in .env, defaults below):
#   PRE_STRESS     — idle observation before stressor starts (seconds)
#   OBSERVATION    — duration of each in-stress observation window (seconds)
#   WARMUP_DURATION — CPU warm-up before experiments begin (seconds)
#   FREQUENCY      — locked frequency for workload core (MHz)
#
# Per-experiment timeline:
#
#   |<-- PRE_STRESS -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- PRE_STRESS -->|
#   idle               stressor starts     C-states OFF        C-states ON         stressor killed    idle
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$TOP_DIR/common.sh"

# ─── Load topology and timing from .env ──────────────────────────────────────

_load_env() {
    local env_file="$TOP_DIR/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found in $TOP_DIR"; exit 1; }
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

# ─── SmartWatts lifecycle ────────────────────────────────────────────────────

_start_smartwatts() {
    echo "Starting SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" up -d
    echo "Waiting for SmartWatts to initialize (20s)..."
    sleep 20
}

_stop_smartwatts() {
    echo "Stopping SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" down || true
}

_clean_smartwatts_data() {
    echo "Cleaning previous SmartWatts data..."
    "$SCRIPT_DIR/cleanup.sh"
}

# ─── Functions ────────────────────────────────────────────────────────────────

_estimate_minutes() {
    local n=$1
    local per_exp=$(( PRE_STRESS + STRESS_DURATION + PRE_STRESS ))
    local total=$(( WARMUP_DURATION + n * per_exp ))
    echo $(( total / 60 ))
}

_init_dirs() {
    mkdir -p ./data
    chmod 777 ./data
    printf 'start,stressor,disabled,enabled,stopped,post_stop\n' > ./data/timestamps.csv
    > ./data/tmp_pid.txt
    rm -rf ./extracted
}

_run_experiment() {
    local experiment_index=$1

    echo "=== Experiment ${experiment_index} ==="

    # Window 0: pre-stressor idle baseline
    local TS_START
    TS_START=$(date +%s)
    echo "  [1/5] Pre-stress idle observation (${PRE_STRESS}s)..."
    sleep "${PRE_STRESS}"

    # Window 1: stressor running, C-states untouched
    echo "  [2/5] Launching stressor on CPU ${WORKLOAD_CPU}, observing (${OBSERVATION}s)..."
    local TS_STRESSOR
    TS_STRESSOR=$(date +%s)
    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "${STRESS_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_ppid=$!
    _record_stressor_pid "tmp_pid" "${WORKLOAD_CPU}"
    local stress_pid
    stress_pid=$(tail -1 "./data/tmp_pid.txt")
    sleep "${OBSERVATION}"

    # Window 2: C-states disabled on idle cores
    echo "  [3/5] Disabling C-states on idle cores (${IDLE_CPU_ARRAY[*]}), observing (${OBSERVATION}s)..."
    local TS_DISABLED
    TS_DISABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
    sleep "${OBSERVATION}"

    # Window 3: C-states re-enabled
    echo "  [4/5] Re-enabling C-states, observing (${OBSERVATION}s)..."
    local TS_ENABLED
    TS_ENABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    sleep "${OBSERVATION}"

    # Kill stressor, observe return to idle
    echo "  [5/5] Stopping stressor, observing post-stress idle (${PRE_STRESS}s)..."
    kill "$stress_pid" "$stress_ppid" 2>/dev/null || true
    wait "$stress_pid" 2>/dev/null || true
    wait "$stress_ppid" 2>/dev/null || true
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
    local extracted="./extracted"

    for metric_dir in host consumer; do
        [[ -d "$extracted/$metric_dir" ]] || continue
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir ./data --input-dir "$extracted/$metric_dir" \
            --metrics consumption \
            --output "$extracted/consumption_${metric_dir}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done

    echo "Plots done. Results in $extracted/"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    _run_plots "$@"
    exit 0
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 [N]  or  $0 plot [plot-args]"
    exit 1
fi

ESTIMATED=$(_estimate_minutes "$N")

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  SmartWatts Test — ${N} experiment(s)"
printf "  Estimated total time: ~%d minutes\n" "$ESTIMATED"
echo "  CPU topology: WORKLOAD=${WORKLOAD_CPU}  IDLE=${IDLE_CPU_ARRAY[*]}  IRQ_SINK=${IRQ_CPU}"
echo "  Frequency: ${FREQUENCY} MHz (restore range: ${HW_FREQ_MIN_MHZ}–${HW_FREQ_MAX_MHZ} MHz)"
echo "  Timings: PRE_STRESS=${PRE_STRESS}s  OBSERVATION=${OBSERVATION}s  STRESS_DURATION=${STRESS_DURATION}s  WARMUP=${WARMUP_DURATION}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

_check_isolcpus
_check_governor
_reduce_noise

_warmup  # disabled for now

_clean_smartwatts_data
_init_dirs
_start_smartwatts

for i in $(seq 1 "$N"); do
    _run_experiment "$i"
done

_stop_smartwatts

echo "Extracting SmartWatts data..."
"$SCRIPT_DIR/extract.sh"

_restore_noise

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" ./data ./extracted 2>/dev/null || true

echo ""
echo "Done. Data in ./data/ and ./extracted/"
echo "Run plotting via formula.sh or directly: ./smartwatts/test.sh plot"
