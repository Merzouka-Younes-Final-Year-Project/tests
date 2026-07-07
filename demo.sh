#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# demo.sh — Interactive contention + SMT demonstration
#
# Usage:
#   ./demo.sh [N]
#
#   N — number of iterations to run each main phase (default: 1)
#
# Required .env variables:
#   WORKLOAD_CPU      — fallback default for DEMO_WORKLOAD_CPU
#   TARGET_CPU        — fallback default for DEMO_TARGET_CPU
#   FREQUENCY         — frequency (MHz) to lock demo CPUs to
#
# Optional .env variables:
#   DEMO_WORKLOAD_CPU — CPU for the primary stressor
#   DEMO_TARGET_CPU   — CPU for the contention / separate SMT stressor
#   IRQ_CPU           — CPU to receive all pinned IRQs (defaults to 0)
#
# No measurements are recorded; this script only orchestrates stress-ng to
# visualize contention and SMT effects in htop, turbostat, etc.
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── Demo defaults ────────────────────────────────────────────────────────────
DEMO_PHASE_SECONDS=60

# ─── Command-line arguments ───────────────────────────────────────────────────
DEMO_ITERATIONS="${1:-1}"
[[ "$DEMO_ITERATIONS" =~ ^[0-9]+$ ]] || {
    echo "ERROR: N must be a positive integer (got: '$DEMO_ITERATIONS')"
    exit 1
}
(( DEMO_ITERATIONS >= 1 )) || {
    echo "ERROR: N must be >= 1"
    exit 1
}

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || {
        echo "ERROR: .env not found."
        echo "  Copy .env.example to .env and configure for this system."
        exit 1
    }
    source "$env_file"

    for var in WORKLOAD_CPU TARGET_CPU FREQUENCY; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done

    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    [[ "$TARGET_CPU" =~ ^[0-9]+$ ]]   || { echo "ERROR: TARGET_CPU must be a single integer"; exit 1; }
    [[ "$FREQUENCY" =~ ^[0-9]+$ ]]    || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    DEMO_WORKLOAD_CPU="${DEMO_WORKLOAD_CPU:-$WORKLOAD_CPU}"
    DEMO_TARGET_CPU="${DEMO_TARGET_CPU:-$TARGET_CPU}"

    [[ "$DEMO_WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: DEMO_WORKLOAD_CPU must be a single integer"; exit 1; }
    [[ "$DEMO_TARGET_CPU" =~ ^[0-9]+$ ]]   || { echo "ERROR: DEMO_TARGET_CPU must be a single integer"; exit 1; }

    if [[ "$DEMO_WORKLOAD_CPU" == "$DEMO_TARGET_CPU" ]]; then
        echo "ERROR: DEMO_WORKLOAD_CPU and DEMO_TARGET_CPU must be different."
        exit 1
    fi

    # Auto-detect adjacent SMT sibling
    local siblings
    siblings=$(cat "/sys/devices/system/cpu/cpu${DEMO_WORKLOAD_CPU}/topology/thread_siblings_list"  || true)
    if [[ -z "$siblings" ]]; then
        echo "ERROR: Cannot read thread_siblings_list for CPU ${DEMO_WORKLOAD_CPU}."
        exit 1
    fi
    DEMO_ADJACENT_CPU=$(echo "$siblings" | tr ',' '\n' | grep -v "^${DEMO_WORKLOAD_CPU}$" | head -1)
    if [[ -z "$DEMO_ADJACENT_CPU" ]]; then
        echo "ERROR: CPU ${DEMO_WORKLOAD_CPU} has no SMT sibling."
        exit 1
    fi

    if [[ "$DEMO_TARGET_CPU" == "$DEMO_ADJACENT_CPU" ]]; then
        echo "ERROR: DEMO_TARGET_CPU ($DEMO_TARGET_CPU) is the SMT sibling of DEMO_WORKLOAD_CPU."
        echo "  Choose a different core for the separate SMT phase."
        exit 1
    fi

    IRQ_CPU="${IRQ_CPU:-0}"
    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    _compute_masks

    _read_hw_freq "$DEMO_WORKLOAD_CPU"
}

_cleanup() {
    echo ""
    echo "=== Cleaning up ==="
    pkill -f "stress-ng"  || true
    sleep 1
    _restore_noise
}

_lock_frequency() {
    local cpu=$1 freq=$2
    echo "  Locking CPU ${cpu} to ${freq} MHz"
    cpupower -c "$cpu" frequency-set -g userspace -u "${freq}MHz" -d "${freq}MHz"
}

_set_max_frequency() {
    local cpu=$1
    echo "  Setting CPU ${cpu} to max frequency (${HW_FREQ_MAX_MHZ} MHz)"
    cpupower -c "$cpu" frequency-set -g userspace -u "${HW_FREQ_MAX_MHZ}MHz" -d "${HW_FREQ_MAX_MHZ}MHz"
}

_wait_enter() {
    echo ""
    read -rp "Press Enter to continue to SMT phase..."
    echo ""
}

# ─── Demo-specific system noise reduction / restore ───────────────────────────

_reduce_noise() {
    echo "=== Reducing system noise ==="
    _disable_turbo_boost
    echo userspace | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor >/dev/null
    for f in /proc/irq/*/smp_affinity; do
        echo "$IRQ_AFFINITY_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
    echo "  Locking all CPUs to ${HW_FREQ_MIN_MHZ} MHz"
    cpupower frequency-set -g userspace -u "${HW_FREQ_MIN_MHZ}MHz" -d "${HW_FREQ_MIN_MHZ}MHz"
    echo "System tuned. Settling 5s..."
    sleep 5
}

_restore_noise() {
    echo "=== Restoring system ==="
    _enable_turbo_boost
    cpupower idle-set --enable-all 2>/dev/null || true

    # Ensure hardware limits are populated; read them if the caller hasn't already.
    if [[ -z "${HW_FREQ_MIN_MHZ}" || -z "${HW_FREQ_MAX_MHZ}" ]]; then
        _read_hw_freq "${DEMO_WORKLOAD_CPU:-0}"
    fi
    echo "  Restoring CPU frequency limits: ${HW_FREQ_MIN_MHZ} MHz – ${HW_FREQ_MAX_MHZ} MHz"
    cpupower frequency-set -g performance \
        -d "${HW_FREQ_MIN_MHZ}MHz" \
        -u "${HW_FREQ_MAX_MHZ}MHz" 2>/dev/null || true
    for f in /proc/irq/*/smp_affinity; do
        echo "$ALL_CPU_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
    echo "Restored."
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env
trap _cleanup EXIT
mkdir -p ./data
_reduce_noise

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Demo: Contention → SMT"
echo "  Workload CPU: ${DEMO_WORKLOAD_CPU}  |  Target CPU: ${DEMO_TARGET_CPU}  |  Adjacent CPU: ${DEMO_ADJACENT_CPU}"
echo "  Lock frequency: ${FREQUENCY} MHz  |  Max frequency: ${HW_FREQ_MAX_MHZ} MHz"
echo "  Iterations per phase: ${DEMO_ITERATIONS}  |  Phase duration: ${DEMO_PHASE_SECONDS}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# ── Phase 1: Contention ───────────────────────────────────────────────────────
echo "=== Phase 1: Contention (${DEMO_ITERATIONS} iteration(s)) ==="

_lock_frequency "$DEMO_WORKLOAD_CPU" "${HW_FREQ_MIN_MHZ}"

for ((it=1; it<=DEMO_ITERATIONS; it++)); do
    echo ""
    echo "[Phase 1 / iteration ${it}/${DEMO_ITERATIONS}]"

    echo "  Starting workload stressor on CPU ${DEMO_WORKLOAD_CPU} at 100% load..."
    taskset -c 0 ./stress-ng \
        -c 1 -t 3600 --taskset "$DEMO_WORKLOAD_CPU" --cpu-method prime -q &
    WL_PARENT_PID=$!
    _record_stressor_pid "demo_workload_p1" "$DEMO_WORKLOAD_CPU"
    WL_PID=$(tail -n 1 "./data/demo_workload_p1.txt")
    echo "    child PID ${WL_PID}, parent PID ${WL_PARENT_PID}"

    echo "  Waiting ${DEMO_PHASE_SECONDS}s..."
    sleep "$DEMO_PHASE_SECONDS"

    _set_max_frequency "$DEMO_TARGET_CPU"
    echo "  Starting target stressor on CPU ${DEMO_TARGET_CPU} at 100% load (max freq)..."
    taskset -c 0 ./stress-ng \
        -c 1 -t 3600 --taskset "$DEMO_TARGET_CPU" --cpu-method prime -q &
    TGT_PARENT_PID=$!
    _record_stressor_pid "demo_target_p1" "$DEMO_TARGET_CPU"
    TGT_PID=$(tail -n 1 "./data/demo_target_p1.txt")
    echo "    child PID ${TGT_PID}, parent PID ${TGT_PARENT_PID}"

    echo "  Waiting ${DEMO_PHASE_SECONDS}s..."
    sleep "$DEMO_PHASE_SECONDS"

    echo "  Stopping contention stressors..."
    kill $TGT_PID $WL_PID $TGT_PARENT_PID $WL_PARENT_PID  || true
    wait $WL_PARENT_PID $TGT_PARENT_PID  || true
    kill "$WL_PID" "$TGT_PID"  || true
    wait "$WL_PID" "$TGT_PID"  || true
    kill "$WL_PARENT_PID" "$TGT_PARENT_PID"  || true
    wait "$WL_PARENT_PID" "$TGT_PARENT_PID"  || true
done

_wait_enter

# ── Phase 2: SMT ──────────────────────────────────────────────────────────────
echo "=== Phase 2: SMT (${DEMO_ITERATIONS} iteration(s)) ==="

for ((it=1; it<=DEMO_ITERATIONS; it++)); do
    echo ""
    echo "[Phase 2 / iteration ${it}/${DEMO_ITERATIONS}]"

    echo "  Locking workload and adjacent CPUs to ${FREQUENCY} MHz..."
    _lock_frequency "$DEMO_WORKLOAD_CPU" "$FREQUENCY"
    _lock_frequency "$DEMO_ADJACENT_CPU" "$FREQUENCY"

    echo "  Starting stressors on CPU ${DEMO_WORKLOAD_CPU} + ${DEMO_ADJACENT_CPU} (SMT siblings)..."
    taskset -c 0 ./stress-ng \
        -c 1 -t 3600 --taskset "$DEMO_WORKLOAD_CPU" --cpu-method prime -q &
    WL_PARENT_PID=$!
    _record_stressor_pid "demo_workload_p2" "$DEMO_WORKLOAD_CPU"
    WL_PID=$(tail -n 1 "./data/demo_workload_p2.txt")
    taskset -c 0 ./stress-ng \
        -c 1 -t 3600 --taskset "$DEMO_ADJACENT_CPU" --cpu-method prime -q &
    ADJ_PARENT_PID=$!
    _record_stressor_pid "demo_adjacent_p2" "$DEMO_ADJACENT_CPU"
    ADJ_PID=$(tail -n 1 "./data/demo_adjacent_p2.txt")
    echo "    child PIDs ${WL_PID}, ${ADJ_PID} (parents ${WL_PARENT_PID}, ${ADJ_PARENT_PID})"

    echo "  Waiting ${DEMO_PHASE_SECONDS}s..."
    sleep "$DEMO_PHASE_SECONDS"

    echo "  Stopping SMT stressors..."
    kill "$WL_PID" "$ADJ_PID"  || true
    wait "$WL_PID" "$ADJ_PID"  || true
    kill "$WL_PARENT_PID" "$ADJ_PARENT_PID"  || true
    wait "$WL_PARENT_PID" "$ADJ_PARENT_PID"  || true

    echo "  Resting ${DEMO_PHASE_SECONDS}s..."
    sleep "$DEMO_PHASE_SECONDS"

    echo "  Locking workload and target CPUs to ${FREQUENCY} MHz..."
    _lock_frequency "$DEMO_WORKLOAD_CPU" "$FREQUENCY"
    _lock_frequency "$DEMO_TARGET_CPU" "$FREQUENCY"

    echo "  Starting stressors on CPU ${DEMO_WORKLOAD_CPU} + ${DEMO_TARGET_CPU} (separate cores)..."
    taskset -c 0 ./stress-ng \
        -c 1 -t 3600 --taskset "$DEMO_WORKLOAD_CPU" --cpu-method prime -q &
    WL_PARENT_PID=$!
    _record_stressor_pid "demo_workload_p3" "$DEMO_WORKLOAD_CPU"
    WL_PID=$(tail -n 1 "./data/demo_workload_p3.txt")
    taskset -c 0 ./stress-ng \
        -c 1 -t 3600 --taskset "$DEMO_TARGET_CPU" --cpu-method prime -q &
    TGT_PARENT_PID=$!
    _record_stressor_pid "demo_target_p3" "$DEMO_TARGET_CPU"
    TGT_PID=$(tail -n 1 "./data/demo_target_p3.txt")
    echo "    child PIDs ${WL_PID}, ${TGT_PID} (parents ${WL_PARENT_PID}, ${TGT_PARENT_PID})"

    echo "  Waiting ${DEMO_PHASE_SECONDS}s..."
    sleep "$DEMO_PHASE_SECONDS"

    echo "  Stopping all stressors..."
    kill "$WL_PID" "$TGT_PID"  || true
    wait "$WL_PID" "$TGT_PID"  || true
    kill "$WL_PARENT_PID" "$TGT_PARENT_PID"  || true
    wait "$WL_PARENT_PID" "$TGT_PARENT_PID"  || true
done

echo ""
echo "=== Demo complete ==="
