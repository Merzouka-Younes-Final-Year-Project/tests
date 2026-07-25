#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# workload-vs-idle.sh — Compare energy: C0 core idle vs C0 core loaded
#
# Usage:
#   ./workload-vs-idle.sh [N]         Run N repetitions
#   ./workload-vs-idle.sh plot [ARGS] Re-generate plots only
#
# Single experiment timeline:
#   --- Phase 1: TARGET is in C0 but unloaded ---
#   STABILIZE → start stressor(WORKLOAD) → INTER →
#   disable c-states(TARGET) [p1_disabled] → DURATION →
#   enable c-states(TARGET) [p1_enabled] → INTER →
#   stop stressor [p1_stopped] → STABILIZE
#
#   --- Phase 2: TARGET is in C0 and loaded ---
#   start stressor(WORKLOAD) [p2_stressor] → INTER →
#   disable c-states(TARGET) + start stressor(TARGET) [p2_disabled] → DURATION →
#   enable c-states(TARGET) + stop TARGET stressor [p2_enabled] → INTER →
#   stop stressor [p2_stopped]
#
# Required .env variables:
#   WORKLOAD_CPU   — core that runs the primary stressor
#   TARGET_CPU     — core under observation (single CPU id)
#   IRQ_CPU        — core to receive all pinned IRQs
#
# Optional .env variables (defaults shown):
#   FREQUENCY      — fixed frequency in MHz (default: 2000)
#   STABILIZE      — initial settle / cooldown seconds (default: 60)
#   INTER          — inter-phase gap seconds (default: 30)
#   DURATION       — c-state observation window seconds (default: 60)
# ─────────────────────────────────────────────────────────────────────────────

STABILIZE=60
INTER=30
DURATION=60
FREQUENCY=2000

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="${BASE_DIR:-"${SCRIPT_DIR}/.."}"

DATA_DIR="${BASE_DIR}/data"
TIMESTAMPS_CSV="${DATA_DIR}/timestamps.csv"
ENERGY_JSON="${DATA_DIR}/energy.json"

NOISY_SERVICES=(
    irqbalance thermald cron anacron bluetooth NetworkManager
    wpa_supplicant systemd-timesyncd avahi-daemon cups cups-browsed
    ModemManager snapd packagekit systemd-resolved upower
)

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found."; exit 1; }
    source "$env_file"

    for var in WORKLOAD_CPU TARGET_CPU IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var not set in .env"; exit 1; }
        [[ "${!var}" =~ ^[0-9]+$ ]] || { echo "ERROR: $var must be a single integer"; exit 1; }
    done

    [[ "$WORKLOAD_CPU" != "$TARGET_CPU" ]] || { echo "ERROR: WORKLOAD_CPU and TARGET_CPU must differ"; exit 1; }
    [[ "$IRQ_CPU" != "$WORKLOAD_CPU" ]]   || { echo "ERROR: IRQ_CPU and WORKLOAD_CPU must differ"; exit 1; }
    [[ "$IRQ_CPU" != "$TARGET_CPU" ]]     || { echo "ERROR: IRQ_CPU and TARGET_CPU must differ"; exit 1; }
    [[ "$FREQUENCY" =~ ^[0-9]+$ ]] || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    IRQ_AFFINITY_MASK=$(printf '%x' $(( 1 << IRQ_CPU )))
    local num_cpus; num_cpus=$(nproc --all)
    ALL_CPU_MASK=$(printf '%x' $(( (1 << num_cpus) - 1 )))

    local cpufreq_dir="/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq"
    if [[ -r "${cpufreq_dir}/cpuinfo_min_freq" && -r "${cpufreq_dir}/cpuinfo_max_freq" ]]; then
        HW_FREQ_MIN_MHZ=$(( $(cat "${cpufreq_dir}/cpuinfo_min_freq") / 1000 ))
        HW_FREQ_MAX_MHZ=$(( $(cat "${cpufreq_dir}/cpuinfo_max_freq") / 1000 ))
    else
        HW_FREQ_MIN_MHZ="${FREQUENCY_MIN:-400}"
        HW_FREQ_MAX_MHZ="${FREQUENCY_MAX:-4100}"
    fi
}

# ─── Noise reduction ──────────────────────────────────────────────────────────

_reduce_noise() {
    for svc in "${NOISY_SERVICES[@]}"; do sudo systemctl stop "$svc" 2>/dev/null || true; done
    echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
    echo 0 | sudo tee /proc/sys/kernel/randomize_va_space >/dev/null
    echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor >/dev/null
    echo 1 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true
    for f in /proc/irq/*/smp_affinity; do
        echo "$IRQ_AFFINITY_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
    cpupower -c "${WORKLOAD_CPU}" frequency-set -g performance -u "${FREQUENCY}MHz" -d "${FREQUENCY}MHz" >/dev/null
    cpupower -c "${TARGET_CPU}"   frequency-set -g performance -u "${FREQUENCY}MHz" -d "${FREQUENCY}MHz" >/dev/null
    sleep 5
}

_restore_noise() {
    echo 2 | sudo tee /proc/sys/kernel/randomize_va_space >/dev/null
    echo 0 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true
    cpupower idle-set --enable-all 2>/dev/null || true
    cpupower frequency-set -g performance -d "${HW_FREQ_MIN_MHZ}MHz" -u "${HW_FREQ_MAX_MHZ}MHz" 2>/dev/null || true
    for f in /proc/irq/*/smp_affinity; do
        echo "$ALL_CPU_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
    for svc in "${NOISY_SERVICES[@]}"; do sudo systemctl start "$svc" 2>/dev/null || true; done
}

_stressor() {
    taskset -c "$1" \
        "${BASE_DIR}/stress-ng" \
        -c 1 -t "${2}s" --taskset "$1" --cpu-method prime -q &> /dev/null &
    echo $!
}

ts() { date +%s; }

# ─── Single experiment (both phases) ─────────────────────────────────────────

_run_experiment() {
    local idx=$1
    local p1_start 
    echo "  [${idx}] phase 1: Starting"
    p1_start=$(ts)
    echo "  [${idx}] settling ${STABILIZE}s..."
    sleep "${STABILIZE}"

    # ── Phase 1: TARGET in C0, unloaded ──────────────────────────────────────
    echo "  [${idx}] phase 1: starting stressor on WORKLOAD_CPU ${WORKLOAD_CPU}"
    local p1_stressor p1_disabled p1_enabled p1_stopped
    p1_stressor=$(ts)
    local stress_pid
    stress_pid=$(_stressor "${WORKLOAD_CPU}" "$(( $INTER + $DURATION + $INTER ))")

    echo "  [${idx}] phase 1: Stabilizing"
    sleep "${INTER}"

    echo "  [${idx}] phase 1: disabling c-states on TARGET_CPU ${TARGET_CPU}"
    p1_disabled=$(ts)
    cpupower -c "${TARGET_CPU}" idle-set -D 0 2>/dev/null || true

    echo "  [${idx}] phase 1: Stabilizing"
    sleep "${DURATION}"

    echo "  [${idx}] phase 1: enabling c-states on TARGET_CPU ${TARGET_CPU}"
    p1_enabled=$(ts)
    cpupower -c "${TARGET_CPU}" idle-set --enable-all 2>/dev/null || true

    echo "  [${idx}] phase 1: Stabilizing"
    sleep "${INTER}"

    echo "  [${idx}] phase 1: stopping stressor"
    wait "$stress_pid" 2>/dev/null || true
    p1_stopped=$(ts)

    echo "  [${idx}] Inter phase stabilization"
    sleep "${STABILIZE}"

    # ── Phase 2: TARGET in C0, loaded ────────────────────────────────────────
    echo "  [${idx}] phase 2: starting stressor on WORKLOAD_CPU ${WORKLOAD_CPU}"
    local p2_start p2_stressor p2_disabled p2_enabled p2_stopped
    p2_start=$(ts)
    p2_stressor=$(ts)
    local stress_pid
    stress_pid=$(_stressor "${WORKLOAD_CPU}" "$(( $INTER + $DURATION + $INTER ))")

    echo "  [${idx}] phase 2: Stabilizing"
    sleep "${INTER}"

    echo "  [${idx}] phase 2: disabling c-states + starting stressor on TARGET_CPU ${TARGET_CPU}"
    p2_disabled=$(ts)
    cpupower -c "${TARGET_CPU}" idle-set -D 0 2>/dev/null || true
    local target_stress_pid; target_stress_pid=$(_stressor "${TARGET_CPU}" "${DURATION}")

    echo "  [${idx}] phase 2: Stabilizing"
    sleep "${DURATION}"

    echo "  [${idx}] phase 2: enabling c-states + stopping TARGET stressor"
    p2_enabled=$(ts)
    cpupower -c "${TARGET_CPU}" idle-set --enable-all 2>/dev/null || true
    kill "$target_stress_pid" 2>/dev/null || true; wait "$target_stress_pid" 2>/dev/null || true

    echo "  [${idx}] phase 2: Stabilizing"
    sleep "${INTER}"

    echo "  [${idx}] phase 2: stopping stressor"
    kill "$stress_pid" 2>/dev/null || true; wait "$stress_pid" 2>/dev/null || true
    p2_stopped=$(ts)

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$p1_start" "$p1_stressor" "$p1_disabled" "$p1_enabled" "$p1_stopped" \
        "$p2_start" "$p2_stressor" "$p2_disabled" "$p2_enabled" "$p2_stopped" \
        >> "$TIMESTAMPS_CSV"
    echo "  [${idx}] done"
}

# ─── Extract ──────────────────────────────────────────────────────────────────

_compute_timeout() {
    echo $(( 2 + N * ( 2*STABILIZE + 4*INTER + 2*DURATION ) + 30 ))
}

_extract() {
    echo "Extracting..."
    mkdir -p "${DATA_DIR}/host"

    local next=1 idx=0
    while IFS=',' read -r p1_start _rest; do
        local p2_stopped; p2_stopped=$(echo "$_rest" | awk -F, '{print $9}')
        local out="${DATA_DIR}/host/${next}.json"
        echo "[
$(grep -aE '^\{' "$ENERGY_JSON" | jq --arg s "$p1_start" --arg e "$p2_stopped" \
    'select(.host.timestamp >= ($s|tonumber) and .host.timestamp < ($e|tonumber)) | {consumption: .host.consumption, timestamp: .host.timestamp, idle: (.idle // 0)}' \
    | sed '$!s/}$/},/g' 2>/dev/null)
]" > "$out"
        echo "  Saved $out"
        next=$(( next + 1 ))
        idx=$(( idx + 1 ))
    done < <(tail -n +2 "$TIMESTAMPS_CSV")
    echo "  Extracted $idx experiment(s)"
}

# ─── Plot ─────────────────────────────────────────────────────────────────────

_plot() {
    local extra_args=("$@")
    mkdir -p "${BASE_DIR}/plots"
    "${BASE_DIR}/venv/bin/python" "${BASE_DIR}/scripts/plot.py" \
        --data-dir "$DATA_DIR" \
        --input-dir "${DATA_DIR}/host" \
        --metrics consumption,activation,idle,background \
        --output "${BASE_DIR}/plots/workload-vs-idle.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    echo "→ ${BASE_DIR}/plots/workload-vs-idle.png"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then shift; _plot "$@"; exit 0; fi

N=${1:-1}
[[ "$N" =~ ^[0-9]+$ ]] && (( N >= 1 )) || { echo "Usage: $0 [N] | plot [args]"; exit 1; }

local_total=$(( N * (STABILIZE + INTER + DURATION + INTER + STABILIZE + STABILIZE + INTER + DURATION + INTER) ))
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  workload-vs-idle.sh — ${N} repetition(s)"
printf "  Estimated time: ~%d minutes\n" "$(( local_total / 60 ))"
echo "  WORKLOAD_CPU=${WORKLOAD_CPU}  TARGET_CPU=${TARGET_CPU}  IRQ_CPU=${IRQ_CPU}"
echo "  FREQUENCY=${FREQUENCY}MHz  STABILIZE=${STABILIZE}s  INTER=${INTER}s  DURATION=${DURATION}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 2

mkdir -p "${DATA_DIR}/host"
rm -f "${DATA_DIR}/host"/*.json
> "$ENERGY_JSON"
printf 'start,p1_stressor,p1_disabled,p1_enabled,p1_stopped,p2_start,p2_stressor,p2_disabled,p2_enabled,p2_stopped\n' > "$TIMESTAMPS_CSV"

timeout=$(_compute_timeout)
echo "Starting Scaphandre (timeout=${timeout}s)..."
"${BASE_DIR}/bin/scaphandre" -vvvv json -t "${timeout}" --file "$ENERGY_JSON" 2>/dev/null &
SC_PID=$!
sleep 2

_reduce_noise

for (( i=1; i<=N; i++ )); do
    echo ""
    echo "Experiment ${i}/${N}"
    _run_experiment "$i"
done

echo "Waiting for scaphandre to finish..."
wait "$SC_PID" 2>/dev/null || true
kill -0 "$SC_PID" 2>/dev/null && kill -9 "$SC_PID" 2>/dev/null || true
wait "$SC_PID" 2>/dev/null || true

_restore_noise
_extract
_plot

echo ""
echo "Done. Results in ${DATA_DIR}/host/  |  Plot: plots/workload-vs-idle.png"
