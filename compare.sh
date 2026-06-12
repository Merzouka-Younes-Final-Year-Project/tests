#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# compare.sh — Unified Scaphandre version comparison script
#
# Usage:
#   ./compare.sh <N>          Run N experiments per version (full pipeline)
#   ./compare.sh plot [ARGS]  Re-generate plots only, passing ARGS to plotter
#
# Hardware layout (2 physical cores, 4 logical CPUs with HT):
#   Physical core 0 → logical CPUs 0, 2  (active: OS, scaphandre)
#   Physical core 1 → logical CPUs 1, 3  (idle: C-state deep-sleep target)
#   stress-ng pinned to CPU 2 (HT sibling on core 0, away from idle core)
#
# NOTE: 30 experiments per version is strongly recommended for statistical
#       reliability.
# ─────────────────────────────────────────────────────────────────────────────

# ─── Configuration ────────────────────────────────────────────────────────────

# Number of versions to compare. Each version must have a corresponding
# binary at bin/v<N> (e.g. bin/v1, bin/v2, bin/v3).
NUM_VERSIONS=2

DIVIDER=1
SEED=42
WORKLOAD_CPU=2
IDLE_CPUS="1 3"
STRESS_DURATION=$(( 180 / DIVIDER ))
STABILIZE=$(( 60  / DIVIDER ))
WARMUP_DURATION=300

# ─────────────────────────────────────────────────────────────────────────────

NOISY_SERVICES=(
    irqbalance
    thermald
    cron
    anacron
    bluetooth
    NetworkManager
    wpa_supplicant
    systemd-timesyncd
    avahi-daemon
    cups
    cups-browsed
    ModemManager
    snapd
    packagekit
    systemd-resolved
    upower
)

# ─── Functions ────────────────────────────────────────────────────────────────

_estimate_minutes() {
    local n=$1
    local total_exps=$(( NUM_VERSIONS * n ))
    local total=$(( total_exps * (STABILIZE + STRESS_DURATION) + (total_exps - 1) * STABILIZE + WARMUP_DURATION ))
    echo $(( total / 60 ))
}

_check_prerequisites() {
    local isolated nohz
    isolated=$(cat /sys/devices/system/cpu/isolated | tr -d '\n')
    nohz=$(cat /sys/devices/system/cpu/nohz_full | tr -d '\n')
    if [[ -z "$isolated" ]] || [[ -z "$nohz" ]]; then
        echo "ERROR: isolcpus/nohz_full not configured."
        echo "  Add to GRUB_CMDLINE_LINUX in /etc/default/grub:"
        echo "    isolcpus=${WORKLOAD_CPU} nohz_full=${WORKLOAD_CPU} rcu_nocbs=${WORKLOAD_CPU}"
        echo "  Then: sudo grub2-mkconfig -o /boot/grub2/grub.cfg && reboot"
        exit 1
    fi
    for (( v=1; v<=NUM_VERSIONS; v++ )); do
        [[ -f "bin/v${v}" ]] || { echo "ERROR: bin/v${v} not found."; exit 1; }
    done
}

_build_schedule() {
    # Returns a space-separated interleaved list of version numbers 1..NUM_VERSIONS,
    # each appearing N times, shuffled with a fixed seed for reproducibility.
    local n=$1 seed=$2 num_versions=$3
    python3 - <<EOF
import random
random.seed($seed)
seq = [v for v in range(1, $num_versions + 1) for _ in range($n)]
random.shuffle(seq)
print(" ".join(map(str, seq)))
EOF
}

_reduce_noise() {
    echo "=== Reducing system noise ==="

    for svc in "${NOISY_SERVICES[@]}"; do
        sudo systemctl stop "$svc" 2>/dev/null || true
    done

    echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
    echo 0 | sudo tee /proc/sys/kernel/randomize_va_space >/dev/null

    echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor >/dev/null
    echo 1 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true

    if command -v brightnessctl &>/dev/null; then
        brightnessctl set "10%" 2>/dev/null || true
        pkill -SIGRTMIN+1 i3blocks 2>/dev/null || true
    fi

    for f in /proc/irq/*/smp_affinity; do
        echo 1 | sudo tee "$f" >/dev/null 2>/dev/null || true
    done

    cpupower frequency-set -g performance -u 2000MHz -d 2000MHz

    echo "System tuned. Settling 10s..."
    sleep 10
}

_restore_noise() {
    echo "=== Restoring system ==="

    echo 2 | sudo tee /proc/sys/kernel/randomize_va_space >/dev/null
    echo 0 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true
    cpupower idle-set --enable-all 2>/dev/null || true
    cpupower frequency-set -g performance -d 400MHz -u 4100MHz 2>/dev/null || true

    for f in /proc/irq/*/smp_affinity; do
        echo f | sudo tee "$f" >/dev/null 2>/dev/null || true
    done

    for svc in "${NOISY_SERVICES[@]}"; do
        sudo systemctl start "$svc" 2>/dev/null || true
    done

    echo "Restored. Consider rebooting for full cleanliness."
}

_init_data_dir() {
    mkdir -p data
    > data/start
    > data/disabled
    > data/enabled
    > data/stressor
    > data/energy.json
}

_warmup() {
    echo "=== Warmup (${WARMUP_DURATION}s, results discarded) ==="
    for cpu in $IDLE_CPUS; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "${WARMUP_DURATION}s" --cpu-method prime -q
    for cpu in $IDLE_CPUS; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    echo "Warmup complete. Settling ${STABILIZE}s..."
    sleep "${STABILIZE}"
}

_run_experiment() {
    local idx=$1
    local version=$2
    echo "  [exp ${idx} v${version}] start"

    echo "$(date +%s) ${version}" >> data/start

    echo "  [exp ${idx} v${version}] disabling C-states on idle core (${IDLE_CPUS})"
    echo "$(date +%s) ${version}" >> data/disabled
    for cpu in $IDLE_CPUS; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done

    echo "  [exp ${idx} v${version}] stabilizing ${STABILIZE}s"
    sleep "${STABILIZE}"

    echo "  [exp ${idx} v${version}] launching stress-ng on CPU ${WORKLOAD_CPU}"
    echo "$(date +%s) ${version}" >> data/stressor
    taskset -c "${WORKLOAD_CPU}" \
        /home/merzouka/code/projects/pfe/tests/stress-ng \
        -c 1 -t "${STRESS_DURATION}s" --cpu-method prime -q &
    local stress_pid=$!

    sleep "${STRESS_DURATION}"

    echo "  [exp ${idx} v${version}] enabling C-states"
    echo "$(date +%s) ${version}" >> data/enabled
    for cpu in $IDLE_CPUS; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    wait "$stress_pid" 2>/dev/null || true
    echo "  [exp ${idx} v${version}] done"
}

_run_plots() {
    local extra_args=("$@")
    echo "=== Generating plots ==="
    for (( v=1; v<=NUM_VERSIONS; v++ )); do
        local dir="versions/$v"
        [[ -d "$dir" ]] || { echo "  Skipping v$v (no data)"; continue; }
        echo "  Version $v..."
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/host" \
            --output "$dir/consumption_host.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/consumer" \
            --output "$dir/consumption_consumer.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        echo "  → versions/$v/consumption_{host,consumer}.png"
    done
    echo "Plots done."
}

# ─── Entry point ──────────────────────────────────────────────────────────────

if [[ "${1:-}" == "plot" ]]; then
    shift
    _run_plots "$@"
    exit 0
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 <N>  or  $0 plot [plot-args]"
    exit 1
fi

TOTAL_EXPS=$(( NUM_VERSIONS * N ))
ESTIMATED=$(_estimate_minutes "$N")
TIME_30=$(_estimate_minutes 30)

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Scaphandre Comparison — ${NUM_VERSIONS} version(s), ${N} experiment(s) each (${TOTAL_EXPS} total)"
printf "  Estimated total time: ~%d minutes\n" "$ESTIMATED"
if (( N < 30 )); then
    echo ""
    echo "  ⚠  30 experiments per version is strongly recommended for"
    echo "     statistical reliability (sufficient for CLT + outlier"
    echo "     rejection). Estimated time for N=30: ~${TIME_30} min (~$(( TIME_30 / 60 ))h)."
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 4

_check_prerequisites

echo "=== Cleaning up data directory ==="
./cleanup.sh

# Archive previous results
TS=$(date +%Y%m%d_%H%M%S)
for v in 1 2; do
    if compgen -G "versions/$v/*" >/dev/null 2>&1; then
        mkdir -p "versions/archive/${TS}/$v"
        cp -r "versions/$v/." "versions/archive/${TS}/$v/"
        echo "Archived previous version $v results to versions/archive/${TS}/$v/"
    fi
done

echo "=== Replacing version result folders ==="
for (( v=1; v<=NUM_VERSIONS; v++ )); do
    rm -rf "versions/$v"
    mkdir -p "versions/$v"
done

_init_data_dir
_reduce_noise
_warmup

read -ra SCHEDULE <<< "$(_build_schedule "$N" "$SEED" "$NUM_VERSIONS")"
echo ""
echo "Randomized schedule (seed=${SEED}): ${SCHEDULE[*]}"
echo "(Each of ${NUM_VERSIONS} versions appears ${N} times; ordering affects thermal/idle history)"
echo ""

cp "bin/v1" bin/scaphandre
chmod +x bin/scaphandre

echo "Starting scaphandre (single continuous stream)..."
./bin/scaphandre -vvvv json \
    --process-regex "^stress-ng.+" \
    --file ./data/energy.json \
    2>tmp &
SC_PID=$!
echo "Scaphandre PID ${SC_PID}. Initializing 2s..."
sleep 2

declare -A version_exp_count
for (( v=1; v<=NUM_VERSIONS; v++ )); do
    version_exp_count[$v]=0
done

global_idx=0
for v in "${SCHEDULE[@]}"; do
    global_idx=$(( global_idx + 1 ))
    version_exp_count[$v]=$(( version_exp_count[$v] + 1 ))
    local_idx=${version_exp_count[$v]}

    echo ""
    echo "Global experiment ${global_idx}/${TOTAL_EXPS} — version ${v} (${local_idx}/${N})"
    _run_experiment "${global_idx}" "${v}"

    if (( global_idx < TOTAL_EXPS )); then
        echo "  Inter-experiment rest: ${STABILIZE}s..."
        sleep "${STABILIZE}"
    fi
done

echo ""
echo "Stopping scaphandre..."
kill "$SC_PID" 2>/dev/null || true
wait "$SC_PID" 2>/dev/null || true

echo ""
echo "=== Extracting experiment data ==="
./extract.sh

echo ""
echo "════════════════════════════════════════════════════"
echo "  Generating plots"
echo "════════════════════════════════════════════════════"
_run_plots

_restore_noise

echo ""
versions_list=$(seq -s ", " 1 "$NUM_VERSIONS" | sed 's/\([0-9]*\)/versions\/\1\//g')
echo "Done. Results in ${versions_list}"
echo "Re-plot anytime:  ./compare.sh plot [extra-args]"
