#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# test.sh — Single Scaphandre version test script
#
# Usage:
#   ./test.sh [N]   Run N experiments (default: 1)
#
# Hardware layout (2 physical cores, 4 logical CPUs with HT):
#   Physical core 0 → logical CPUs 0, 2  (active: OS, scaphandre)
#   Physical core 1 → logical CPUs 1, 3  (idle: C-state deep-sleep target)
#   stress-ng pinned to CPU 2 (HT sibling on core 0, away from idle core)
# ─────────────────────────────────────────────────────────────────────────────

DIVIDER=1
WORKLOAD_CPU=2
IDLE_CPUS="1 3"
STRESS_DURATION=$(( 180 / DIVIDER ))
STABILIZE=$(( 60  / DIVIDER ))
WARMUP_DURATION=300

# Services stopped before experiments to eliminate polling/IRQ noise.
# Restarted after. irqbalance listed first — it fights our IRQ pinning.
NOISY_SERVICES=(
    irqbalance        # actively migrates IRQs — conflicts with our affinity setup
    thermald          # thermal-driven frequency adjustments
    cron              # periodic job wakeups
    anacron           # periodic job wakeups
    bluetooth         # IRQ/polling
    NetworkManager    # network polling
    wpa_supplicant    # wireless polling
    systemd-timesyncd # NTP wakeups
    avahi-daemon      # mDNS multicast polling
    cups              # print spooler polling
    cups-browsed      # print spooler polling
    ModemManager      # modem polling
    snapd             # snap daemon periodic wakeups
    packagekit        # background package checks
    systemd-resolved  # DNS caching with timers
    upower            # power event polling
)

# ─── Functions ────────────────────────────────────────────────────────────────

_estimate_minutes() {
    local n=$1
    # total = warmup + stabilize + N*(stabilize + stress + stabilize) + (N-1)*stabilize
    local experiments=$(( n * (STABILIZE + STRESS_DURATION) + (n - 1) * STABILIZE ))
    local total=$(( WARMUP_DURATION + STABILIZE + experiments ))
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
    [[ -f "bin/scaphandre" ]] || { echo "ERROR: bin/scaphandre not found."; exit 1; }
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

    # Brightness ~10% to reduce backlight/GPU power noise
    if command -v brightnessctl &>/dev/null; then
        brightnessctl set "10%" 2>/dev/null || true
        pkill -SIGRTMIN+1 i3blocks 2>/dev/null || true
    fi

    # Pin all IRQs to CPU 0 (mask=1); keeps idle core free of wakeups.
    # irqbalance is already stopped above so it won't fight us.
    for f in /proc/irq/*/smp_affinity; do
        echo 1 | sudo tee "$f" >/dev/null 2>/dev/null || true
    done

    # Lock workload core frequency for reproducibility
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

    # Restore IRQ affinity to all CPUs (4 logical CPUs → mask 0xf)
    for f in /proc/irq/*/smp_affinity; do
        echo f | sudo tee "$f" >/dev/null 2>/dev/null || true
    done

    for svc in "${NOISY_SERVICES[@]}"; do
        sudo systemctl start "$svc" 2>/dev/null || true
    done

    echo "Restored. Consider rebooting for full cleanliness."
}

function init_structure {
    if ! [[ -d ./data/consumer ]]; then
        echo "Creating consumer folder..."
        mkdir -p ./data/consumer/
    fi

    if ! [[ -d ./data/socket ]]; then
        echo "Creating socket folder..."
        mkdir -p ./data/socket/
    fi

    if ! [[ -d ./data/host ]]; then
        echo "Creating host folder..."
        mkdir -p ./data/host/
    fi

    if ! [[ -d ./data/overhead ]]; then
        echo "Creating overhead folder..."
        mkdir -p ./data/overhead/
    fi

    echo "Cleaning up timestamp files and energy data..."
    > ./data/start
    > ./data/disabled
    > ./data/enabled
    > ./data/stressor
    > ./data/stopped
    > ./data/energy.json
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

_warmup() {
    echo "=== Warmup (${WARMUP_DURATION}s, results discarded) ==="
    # Disable C-states on idle core during warmup so the core is primed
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

function run_single_experiment {
    local experiment_index=$1

    echo "=== Experiment ${experiment_index} ==="

    echo "$(date +%s)" >> ./data/start

    # Step 1: disable C-states on idle core → baseline (C-states off)
    echo "  Disabling C-states on idle core (${IDLE_CPUS})..."
    echo "$(date +%s)" >> ./data/disabled
    for cpu in $IDLE_CPUS; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done

    echo "  Stabilizing ${STABILIZE}s..."
    sleep "${STABILIZE}"

    # Launch stressor on isolated CPU
    echo "  Launching stress-ng on CPU ${WORKLOAD_CPU}..."
    echo "$(date +%s)" >> ./data/stressor
    taskset -c "${WORKLOAD_CPU}" \
        /home/merzouka/code/projects/pfe/tests/stress-ng \
        -c 1 -t "${STRESS_DURATION}s" --cpu-method prime -q &
    local stress_pid=$!

    sleep "${STABILIZE}"

    # Step 2: re-enable C-states → dynamic C-state transition
    echo "  Enabling C-states..."
    echo "$(date +%s)" >> ./data/enabled
    for cpu in $IDLE_CPUS; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    wait "$stress_pid" 2>/dev/null || true
    echo "$(date +%s)" >> ./data/stopped
    echo "  Experiment ${experiment_index} done."
}

# ─── Entry point ──────────────────────────────────────────────────────────────

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 [N]"
    exit 1
fi

ESTIMATED=$(_estimate_minutes "$N")

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Scaphandre Test — ${N} experiment(s)"
printf "  Estimated total time: ~%d minutes\n" "$ESTIMATED"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

_check_prerequisites
_reduce_noise

echo "Initializing structure..."
init_structure

_warmup

echo "Starting energy measurement tool (once for all experiments)..."
./bin/scaphandre -vvvv json --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
scaphandre_pid=$!
echo "Scaphandre started with PID: ${scaphandre_pid}. Initializing 2s..."
sleep 2

# Run all experiments with scaphandre running
for i in $(seq 1 "$N"); do
    run_single_experiment "$i"

    if (( i < N )); then
        echo "  Inter-experiment rest: ${STABILIZE}s..."
        sleep "${STABILIZE}"
    fi
done

echo "Stopping energy measurement tool..."
kill "$scaphandre_pid" 2>/dev/null || true
wait "$scaphandre_pid" 2>/dev/null || true

echo "All experiments complete. Extracting data..."
./extract.sh

_restore_noise

echo ""
echo "Done. Results in ./data/"
