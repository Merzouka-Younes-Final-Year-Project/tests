#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# c-state.sh — Observe host energy across 4 phases of C-state/frequency changes
#
# Usage:
#   ./c-state.sh [N]             Run N experiment repetitions (default: 1)
#   ./c-state.sh plot [ARGS]     Re-generate plots only
#
# Phases (each separated by INTER gap):
#   1. Freq only:        set_freq -DURATION- reset_freq -INTER-
#   2. C-states only:    disable_cstate -DURATION- enable_cstate -INTER-
#   3. Freq then cstate: set_freq -INTER- disable_cstate -DURATION- enable_cstate -INTER- reset_freq -INTER-
#   4. Cstate then freq: disable_cstate -INTER- set_freq -DURATION- reset_freq -INTER- enable_cstate -INTER-
#
# Timing defaults (override in .env):
#   DURATION=60   seconds each state persists (main observation window)
#   INTER=30      seconds between phases / composite sub-events
#   STABILIZE=60  seconds to settle before first phase
# ─────────────────────────────────────────────────────────────────────────────

DURATION=60
INTER=30
STABILIZE=60
FREQUENCY=2000

HOST_DIR="data/host/c-state"
TIMESTAMPS_CSV="data/timestamps.csv"
ENERGY_JSON="data/energy.json"

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found."; exit 1; }
    source "$env_file"

    for var in IDLE_CPUS; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var not set in .env"; exit 1; }
    done

    [[ "$FREQUENCY" =~ ^[0-9]+$ ]] || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    # Parse IDLE_CPUS into array
    IDLE_CPU_ARRAY=()
    IFS=',' read -ra _raw <<< "$IDLE_CPUS"
    for _tok in "${_raw[@]}"; do
        if [[ "$_tok" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            for (( c=${BASH_REMATCH[1]}; c<=${BASH_REMATCH[2]}; c++ )); do IDLE_CPU_ARRAY+=("$c"); done
        elif [[ "$_tok" =~ ^[0-9]+$ ]]; then
            IDLE_CPU_ARRAY+=("$_tok")
        else
            echo "ERROR: Bad token '$_tok' in IDLE_CPUS"; exit 1
        fi
    done
    (( ${#IDLE_CPU_ARRAY[@]} > 0 )) || { echo "ERROR: IDLE_CPUS empty"; exit 1; }

    # Read hw freq limits for restore
    local first_cpu="${IDLE_CPU_ARRAY[0]}"
    local cpufreq_dir="/sys/devices/system/cpu/cpu${first_cpu}/cpufreq"
    if [[ -r "${cpufreq_dir}/cpuinfo_min_freq" && -r "${cpufreq_dir}/cpuinfo_max_freq" ]]; then
        HW_FREQ_MIN_MHZ=$(( $(cat "${cpufreq_dir}/cpuinfo_min_freq") / 1000 ))
        HW_FREQ_MAX_MHZ=$(( $(cat "${cpufreq_dir}/cpuinfo_max_freq") / 1000 ))
    else
        HW_FREQ_MIN_MHZ="${FREQUENCY_MIN:-400}"
        HW_FREQ_MAX_MHZ="${FREQUENCY_MAX:-4100}"
    fi

    [[ -n "${IRQ_CPU:-}" ]] || { echo "ERROR: IRQ_CPU not set in .env"; exit 1; }
    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    IRQ_AFFINITY_MASK=$(printf '%x' $(( 1 << IRQ_CPU )))
    local num_cpus; num_cpus=$(nproc --all)
    ALL_CPU_MASK=$(printf '%x' $(( (1 << num_cpus) - 1 )))
}

# ─── Helpers ──────────────────────────────────────────────────────────────────

_set_freq() {
    cpupower frequency-set -g performance -u "${FREQUENCY}MHz" -d "${FREQUENCY}MHz" >/dev/null
}

_reset_freq() {
    cpupower frequency-set -g performance -d "${HW_FREQ_MIN_MHZ}MHz" -u "${HW_FREQ_MAX_MHZ}MHz" >/dev/null 2>/dev/null || true
}

_disable_cstates() {
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
}

_enable_cstates() {
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
}

_pin_irqs() {
    sudo systemctl stop irqbalance 2>/dev/null || true
    for f in /proc/irq/*/smp_affinity; do
        echo "$IRQ_AFFINITY_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
}

_reset_irqs() {
    for f in /proc/irq/*/smp_affinity; do
        echo "$ALL_CPU_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
    sudo systemctl start irqbalance 2>/dev/null || true
}

ts() { date +%s; }

# ─── Single full experiment ───────────────────────────────────────────────────

_run_experiment() {
    local idx=$1
    echo "  [exp ${idx}] settling ${STABILIZE}s..."
    sleep "${STABILIZE}"

    local TS_START
    local TS_P1_FREQ_SET TS_P1_FREQ_RESET
    local TS_P2_CSTATE_DISABLED TS_P2_CSTATE_ENABLED
    local TS_P3_FREQ_SET TS_P3_CSTATE_DISABLED TS_P3_CSTATE_ENABLED TS_P3_FREQ_RESET
    local TS_P4_CSTATE_DISABLED TS_P4_FREQ_SET TS_P4_FREQ_RESET TS_P4_CSTATE_ENABLED

    TS_START=$(ts)
    echo "  [exp ${idx}] start"

    # ── Phase 1: Freq only ────────────────────────────────────────────────────
    echo "  [exp ${idx}] phase 1: set freq + pin IRQs"
    TS_P1_FREQ_SET=$(ts); _set_freq; _pin_irqs
    sleep "${DURATION}"
    echo "  [exp ${idx}] phase 1: reset freq + reset IRQs"
    TS_P1_FREQ_RESET=$(ts); _reset_freq; _reset_irqs
    sleep "${INTER}"

    # ── Phase 2: C-states only ────────────────────────────────────────────────
    echo "  [exp ${idx}] phase 2: disable c-states + pin IRQs"
    TS_P2_CSTATE_DISABLED=$(ts); _disable_cstates; _pin_irqs
    sleep "${DURATION}"
    echo "  [exp ${idx}] phase 2: enable c-states + reset IRQs"
    TS_P2_CSTATE_ENABLED=$(ts); _enable_cstates; _reset_irqs
    sleep "${INTER}"

    # ── Phase 3: Freq first, then C-states ───────────────────────────────────
    echo "  [exp ${idx}] phase 3: set freq + pin IRQs"
    TS_P3_FREQ_SET=$(ts); _set_freq; _pin_irqs
    sleep "${INTER}"
    echo "  [exp ${idx}] phase 3: disable c-states"
    TS_P3_CSTATE_DISABLED=$(ts); _disable_cstates
    sleep "${DURATION}"
    echo "  [exp ${idx}] phase 3: enable c-states"
    TS_P3_CSTATE_ENABLED=$(ts); _enable_cstates
    sleep "${INTER}"
    echo "  [exp ${idx}] phase 3: reset freq + reset IRQs"
    TS_P3_FREQ_RESET=$(ts); _reset_freq; _reset_irqs
    sleep "${INTER}"

    # ── Phase 4: C-states first, then freq ───────────────────────────────────
    echo "  [exp ${idx}] phase 4: disable c-states + pin IRQs"
    TS_P4_CSTATE_DISABLED=$(ts); _disable_cstates; _pin_irqs
    sleep "${INTER}"
    echo "  [exp ${idx}] phase 4: set freq"
    TS_P4_FREQ_SET=$(ts); _set_freq
    sleep "${DURATION}"
    echo "  [exp ${idx}] phase 4: reset freq"
    TS_P4_FREQ_RESET=$(ts); _reset_freq
    sleep "${INTER}"
    echo "  [exp ${idx}] phase 4: enable c-states + reset IRQs"
    TS_P4_CSTATE_ENABLED=$(ts); _enable_cstates; _reset_irqs
    sleep "${INTER}"

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$TS_START" \
        "$TS_P1_FREQ_SET" "$TS_P1_FREQ_RESET" \
        "$TS_P2_CSTATE_DISABLED" "$TS_P2_CSTATE_ENABLED" \
        "$TS_P3_FREQ_SET" "$TS_P3_CSTATE_DISABLED" "$TS_P3_CSTATE_ENABLED" "$TS_P3_FREQ_RESET" \
        "$TS_P4_CSTATE_DISABLED" "$TS_P4_FREQ_SET" "$TS_P4_FREQ_RESET" "$TS_P4_CSTATE_ENABLED" \
        >> "$TIMESTAMPS_CSV"

    echo "  [exp ${idx}] done"
}

# ─── Extract host data ────────────────────────────────────────────────────────

_compute_timeout() {
    echo $(( 2 + (2*N - 1)*STABILIZE + 4*N*DURATION + 8*N*INTER + 30 ))
}

_extract() {
    echo "Extracting host data..."

    local next_exp=1
    if compgen -G "${HOST_DIR}/*.json" >/dev/null 2>&1; then
        local max=0
        for f in "${HOST_DIR}"/*.json; do
            n=$(basename "$f" .json)
            [[ "$n" =~ ^[0-9]+$ ]] && (( n > max )) && max=$n
        done
        next_exp=$(( max + 1 ))
    fi

    local start_values=()
    while IFS=',' read -r start _rest; do
        start_values+=("$start")
    done < <(awk -F, 'NR>1' "$TIMESTAMPS_CSV")

    local num=${#start_values[@]}
    for (( i=0; i<num; i++ )); do
        local exp_num=$(( next_exp + i ))
        local start_ts="${start_values[$i]}"
        local end_ts
        if (( i + 1 < num )); then
            end_ts="${start_values[$((i+1))]}"
        else
            end_ts=9999999999
        fi

        echo "[
$(grep -aE '{.+' "$ENERGY_JSON" | jq --arg s "$start_ts" --arg e "$end_ts" \
    'select(.host.timestamp >= ($s|tonumber) and .host.timestamp < ($e|tonumber)) | {consumption: .host.consumption, timestamp: .host.timestamp, idle: (.idle // 0)}' \
    | sed '$!s/}$/},/g' 2>/dev/null)
]" > "${HOST_DIR}/${exp_num}.json"
        echo "  Saved ${HOST_DIR}/${exp_num}.json"
    done
}

# ─── Plot ─────────────────────────────────────────────────────────────────────

_plot() {
    local extra_args=("$@")
    mkdir -p plots
    echo "Generating plot..."
    venv/bin/python scripts/plot.py \
        --data-dir data \
        --input-dir "$HOST_DIR" \
        --metrics consumption,activation,idle,background \
        --output plots/c-state_host.png \
        "${extra_args[@]+"${extra_args[@]}"}"
    echo "→ plots/c-state_host.png"
}

# ─── Entry point ─────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift; _plot "$@"; exit 0
fi

N=${1:-1}
[[ "$N" =~ ^[0-9]+$ ]] && (( N >= 1 )) || { echo "Usage: $0 [N] | plot [args]"; exit 1; }

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  c-state.sh — ${N} repetition(s)"
printf "  Estimated time: ~%d minutes\n" \
    "$(( ( N * (STABILIZE + 4*DURATION + 8*INTER) + (N-1)*STABILIZE ) / 60 ))"
echo "  DURATION=${DURATION}s  INTER=${INTER}s  STABILIZE=${STABILIZE}s"
echo "  FREQUENCY=${FREQUENCY}MHz  IDLE_CPUS=${IDLE_CPU_ARRAY[*]}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 2

# Clean data dir and reinitialise
./cleanup.sh
mkdir -p "$HOST_DIR"
> "$ENERGY_JSON"
printf 'start,p1_freq_set,p1_freq_reset,p2_cstate_disabled,p2_cstate_enabled,p3_freq_set,p3_cstate_disabled,p3_cstate_enabled,p3_freq_reset,p4_cstate_disabled,p4_freq_set,p4_freq_reset,p4_cstate_enabled\n' > "$TIMESTAMPS_CSV"

timeout=$(_compute_timeout)
echo "Starting Scaphandre (timeout=${timeout}s)..."
./bin/scaphandre -vvvv json -t "${timeout}" --file "$ENERGY_JSON" 2>tmp &
SC_PID=$!
echo "Scaphandre PID ${SC_PID}. Initializing 2s..."
sleep 2

for (( i=1; i<=N; i++ )); do
    echo ""
    echo "Experiment ${i}/${N}"
    _run_experiment "$i"
    if (( i < N )); then
        echo "  Inter-experiment rest: ${STABILIZE}s..."
        sleep "${STABILIZE}"
    fi
done

echo "Waiting for scaphandre to finish..."
wait "$SC_PID" 2>/dev/null || true
kill -0 "$SC_PID" 2>/dev/null && kill -9 "$SC_PID" 2>/dev/null || true
wait "$SC_PID" 2>/dev/null || true

_extract
_plot

echo ""
echo "Done. Results in ${HOST_DIR}/  |  Plot: plots/c-state_host.png"
