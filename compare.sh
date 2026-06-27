#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# compare.sh — Unified Scaphandre version comparison script
#
# Usage:
#   ./compare.sh <N>          Run N experiments per version (full pipeline)
#   ./compare.sh plot [ARGS]  Re-generate plots only, passing ARGS to plotter
#
# All configuration is read from .env (copy .env.example and configure per
# system). Required variables:
#   WORKLOAD_CPU      — single logical CPU for the stressor (isolcpus target)
#   IDLE_CPUS         — comma-separated logical CPUs to hold idle (C-state targets)
#   IRQ_CPU           — single logical CPU to receive all pinned IRQs
#
# Timing variables (set in .env, defaults below):
#   PRE_STRESS        — idle window before stressor starts and after it stops (s)
#   OBSERVATION       — each of the three in-stress observation windows (s)
#                       STRESS_DURATION is derived as OBSERVATION * 3.
#   WARMUP_DURATION   — warm-up duration before each version's experiments (s)
#   FREQUENCY         — locked frequency for workload core (MHz)
#
# Optional:
#   SEED              — RNG seed for schedule randomisation (default: 42)
#
# Per-experiment timeline:
#
#   |<-- PRE_STRESS -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- PRE_STRESS -->|
#   idle               stressor starts     C-states OFF        C-states ON         stressor killed    idle
#
# NOTE: 30 experiments per version is strongly recommended for statistical
#       reliability.
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

NUM_VERSIONS=2
SEED=42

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

    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]      || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    [[ "$IRQ_CPU" != "$WORKLOAD_CPU" ]] || {
        echo "ERROR: IRQ_CPU ($IRQ_CPU) and WORKLOAD_CPU ($WORKLOAD_CPU) cannot be the same core."
        exit 1
    }

    [[ "$FREQUENCY" =~ ^[0-9]+$ ]] || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    _compute_masks
    _read_hw_freq "$WORKLOAD_CPU"
}

# ─── Functions ────────────────────────────────────────────────────────────────

_estimate_minutes() {
    local n=$1
    # Per version: warmup + N*(PRE_STRESS + STRESS_DURATION + PRE_STRESS)
    local per_version=$(( WARMUP_DURATION + n * (PRE_STRESS + STRESS_DURATION + PRE_STRESS) ))
    echo $(( NUM_VERSIONS * per_version / 60 ))
}

_compute_timeout() {
    echo $(( 2 + N * ( PRE_STRESS + OBSERVATION * 3 + PRE_STRESS ) + 30 ))
}

_check_prerequisites() {
    _check_isolcpus
    _check_governor
    for v in v1 v2; do
        [[ -f "bin/$v" ]] || { echo "ERROR: bin/$v not found."; exit 1; }
    done
}

_build_schedule() {
    local n=$1 seed=$2
    python3 - <<EOF
import random
random.seed($seed)
seq = [1]*$n + [2]*$n
random.shuffle(seq)
print(" ".join(map(str, seq)))
EOF
}

_init_dirs() {
    for v in 1 2; do
        mkdir -p "versions/$v/socket" "versions/$v/consumer" "versions/$v/host" "versions/$v/overhead" "versions/$v/cores" "versions/$v/expected" "versions/$v/cores_sum"
    done
    mkdir -p data/socket data/consumer data/host data/overhead
}

_reset_data() {
    printf 'start,stressor,disabled,enabled,stopped,post_stop\n' > data/timestamps.csv
    > data/energy.json
    rm -f data/socket/*.json data/consumer/*.json data/host/*.json data/overhead/*.json 2>/dev/null || true
    rm -rf data/cores
}

_run_experiment() {
    local idx=$1
    echo "  [exp ${idx}] start"

    # ── Window 0: pre-stressor idle baseline ─────────────────────────────────
    local TS_START
    TS_START=$(date +%s)
    echo "  [exp ${idx}] pre-stress idle (${PRE_STRESS}s)"
    sleep "${PRE_STRESS}"

    # ── Window 1: stressor running, C-states untouched ───────────────────────
    echo "  [exp ${idx}] launching stress-ng on CPU ${WORKLOAD_CPU}, observing (${OBSERVATION}s)"
    local TS_STRESSOR
    TS_STRESSOR=$(date +%s)
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "${STRESS_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid=$!
    sleep "${OBSERVATION}"

    # ── Window 2: C-states disabled ───────────────────────────────────────────
    echo "  [exp ${idx}] disabling C-states on (${IDLE_CPU_ARRAY[*]}), observing (${OBSERVATION}s)"
    local TS_DISABLED
    TS_DISABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
    sleep "${OBSERVATION}"

    # ── Window 3: C-states re-enabled ─────────────────────────────────────────
    echo "  [exp ${idx}] enabling C-states, observing (${OBSERVATION}s)"
    local TS_ENABLED
    TS_ENABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    sleep "${OBSERVATION}"

    # ── Post-stop idle window ─────────────────────────────────────────────────
    echo "  [exp ${idx}] stopping stressor, observing post-stress idle (${PRE_STRESS}s)"
    kill "$stress_pid" 2>/dev/null || true
    wait "$stress_pid" 2>/dev/null || true
    local TS_STOPPED
    TS_STOPPED=$(date +%s)
    sleep "${PRE_STRESS}"
    local TS_POST_STOP
    TS_POST_STOP=$(date +%s)

    printf '%s,%s,%s,%s,%s,%s\n' \
        "$TS_START" "$TS_STRESSOR" "$TS_DISABLED" "$TS_ENABLED" "$TS_STOPPED" "$TS_POST_STOP" \
        >> data/timestamps.csv
    echo "  [exp ${idx}] done"
}

_run_plots() {
    local extra_args=("$@")
    echo "=== Generating plots ==="
    for v in 1 2; do
        local dir="versions/$v"
        [[ -d "$dir" ]] || { echo "  Skipping v$v (no data)"; continue; }
        echo "  Version $v..."
        for metric in socket host; do
            venv/bin/python scripts/plot.py \
                --data-dir "$dir" --input-dir "$dir/$metric" \
                --metrics consumption,activation,idle,background \
                --output "$dir/consumption_${metric}.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
        done
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/socket" \
            --metrics core_domain_consumption,core_domain_background \
            --output "$dir/consumption_core_domain.png" \
            "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
        for metric in consumer overhead; do
            venv/bin/python scripts/plot.py \
                --data-dir "$dir" --input-dir "$dir/$metric" \
                --metrics consumption \
                --output "$dir/consumption_${metric}.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
        done
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/expected" \
            --metrics expected,consumption \
            --output "$dir/consumption_expected.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        for core_dir in "$dir/cores/"/*/; do
            [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
            venv/bin/python scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics consumption \
                --output "$core_dir/consumption.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
            venv/bin/python scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics proportion \
                --output "$core_dir/proportion.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
            venv/bin/python scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics coefficient \
                --output "$core_dir/coefficient.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
            venv/bin/python scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics coefficient_diff,power_change_microwatts \
                --output "$core_dir/coef_diff_vs_power_change.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
            venv/bin/python scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics proportion_ratio \
                --y-label "Ratio" \
                --output "$core_dir/proportion_ratio.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
        done
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/cores/agg" \
            --metrics avg_proportion_ratio \
            --y-label "Ratio" \
            --output "$dir/cores/agg/avg_proportion_ratio.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/cores_sum" \
            --metrics cores_sum,reference \
            --output "$dir/consumption_cores_sum.png" \
            "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
        echo "  → versions/$v/consumption_{socket,consumer,host,overhead}.png + cores/*/{consumption,proportion,coefficient}.png"
    done
    echo "Plots done."
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    _run_plots "$@"
    [[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" versions/
    exit 0
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 <N>  or  $0 plot [plot-args]"
    exit 1
fi

ESTIMATED=$(_estimate_minutes "$N")
TIME_30=$(_estimate_minutes 30)

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Scaphandre Comparison — ${N} experiment(s) per version"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  CPU topology: WORKLOAD=${WORKLOAD_CPU}  IDLE=${IDLE_CPU_ARRAY[*]}  IRQ_SINK=${IRQ_CPU}"
echo "  Frequency: ${FREQUENCY} MHz (restore range: ${HW_FREQ_MIN_MHZ}–${HW_FREQ_MAX_MHZ} MHz)"
echo "  Timings: PRE_STRESS=${PRE_STRESS}s  OBSERVATION=${OBSERVATION}s  STRESS_DURATION=${STRESS_DURATION}s (derived)  WARMUP=${WARMUP_DURATION}s  SEED=${SEED}"
if (( N < 30 )); then
    echo ""
    echo "  ⚠  30 experiments per version is strongly recommended for"
    echo "     statistical reliability. Estimated time for N=30: ~${TIME_30} min (~$(( TIME_30 / 60 ))h)."
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 4

_check_prerequisites

TS=$(date +%Y%m%d_%H%M%S)
for v in 1 2; do
    if [[ -d "versions/$v" ]] && compgen -G "versions/$v/*" >/dev/null 2>&1; then
        mkdir -p "versions/archive/${TS}/$v"
        cp -r "versions/$v/." "versions/archive/${TS}/$v/"
        echo "Archived previous version $v results to versions/archive/${TS}/$v/"
    fi
done

echo "=== Replacing version result folders ==="
for (( v=1; v<=NUM_VERSIONS; v++ )); do
    rm -rf "versions/$v"
    mkdir "versions/$v"
done

_init_dirs

read -ra SCHEDULE <<< "$(_build_schedule "$N" "$SEED")"
echo ""
echo "Randomized schedule (seed=${SEED}): ${SCHEDULE[*]}"
echo "(Each version appears ${N} times; ordering mitigates thermal/idle history bias)"
echo ""

v1_slots=(); v2_slots=(); slot=0
for v in "${SCHEDULE[@]}"; do
    slot=$(( slot + 1 ))
    if (( v == 1 )); then v1_slots+=("$slot"); else v2_slots+=("$slot"); fi
done
echo "Version 1 global slots: ${v1_slots[*]}"
echo "Version 2 global slots: ${v2_slots[*]}"
echo ""

for v in 1 2; do
    echo "════════════════════════════════════════════════════"
    echo "  VERSION $v"
    echo "════════════════════════════════════════════════════"

    _warmup
    _reset_data
    _reduce_noise
    cp "bin/v${v}" bin/scaphandre
    chmod +x bin/scaphandre

    timeout=$(_compute_timeout)
    echo "Starting energy measurement tool (timeout=${timeout}s)..."
    ./bin/scaphandre -vvvv json -t "${timeout}" \
        --process-regex "^stress-ng.+|scaphandre" \
        --file ./data/energy.json \
        2> "./versions/$v/log" &
    SC_PID=$!
    echo "Scaphandre PID ${SC_PID}. Initializing 2s..."
    sleep 2

    if (( v == 1 )); then slots=("${v1_slots[@]}"); else slots=("${v2_slots[@]}"); fi

    exp_idx=0
    for slot in "${slots[@]}"; do
        exp_idx=$(( exp_idx + 1 ))
        echo ""
        echo "Version $v — experiment ${exp_idx}/${N} (global slot ${slot})"
        _run_experiment "${exp_idx}"
    done

    echo ""
    echo "Waiting for scaphandre to finish..."
    wait "$SC_PID" 2>/dev/null || true
    kill -0 "$SC_PID" 2>/dev/null && kill -9 "$SC_PID" 2>/dev/null || true
    wait "$SC_PID" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh --expected --agg --validate

    echo "Saving version $v results..."
    cp data/timestamps.csv data/energy.json "versions/$v/" 2>/dev/null || true
    cp data/socket/*.json   "versions/$v/socket/"   2>/dev/null || true
    cp data/consumer/*.json "versions/$v/consumer/" 2>/dev/null || true
    cp data/host/*.json     "versions/$v/host/"     2>/dev/null || true
    cp data/overhead/*.json "versions/$v/overhead/" 2>/dev/null || true
    mkdir -p "versions/$v/expected"
    cp data/expected/*.json "versions/$v/expected/" 2>/dev/null || true
    for core_dir in data/cores/*/; do
        core_id=$(basename "$core_dir")
        mkdir -p "versions/$v/cores/$core_id"
        cp "$core_dir"*.json "versions/$v/cores/$core_id/" 2>/dev/null || true
    done
    mkdir -p "versions/$v/cores_sum"
    cp data/cores_sum/*.json "versions/$v/cores_sum/" 2>/dev/null || true

    _restore_noise
done

echo ""
echo "════════════════════════════════════════════════════"
echo "  Generating plots"
echo "════════════════════════════════════════════════════"
_run_plots

echo ""
echo "Done. Results in versions/1/ and versions/2/"
echo "Re-plot anytime:  ./compare.sh plot [extra-args]"

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" versions/
