#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# test.sh — Single Scaphandre version test script
#
# Usage:
#   ./test.sh [N]   Run N experiments (default: 1)
#
# CPU topology is read from .env (copy .env.example and configure per system).
# Required variables:
#   WORKLOAD_CPU   — single logical CPU for the stressor (isolcpus target)
#   IDLE_CPUS      — comma-separated logical CPUs to hold idle (C-state targets)
#   IRQ_CPU        — single logical CPU to receive all pinned IRQs
# ─────────────────────────────────────────────────────────────────────────────

# These defaults are overridden by .env values when set.
DIVIDER=1
SEED=42
STRESS_DURATION=180
STABILIZE=60
WARMUP_DURATION=300
FREQUENCY=2000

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

# ─── Load topology from .env ──────────────────────────────────────────────────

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

    # ── Optional overrides from .env (defaults set above) ────────────────────
    if (( DIVIDER != 1 )); then
        STRESS_DURATION=$(( STRESS_DURATION / DIVIDER ))
        STABILIZE=$(( STABILIZE / DIVIDER ))
        WARMUP_DURATION=$(( WARMUP_DURATION / DIVIDER ))
    fi

    # Parse IDLE_CPUS: isolcpus-style comma-separated list with optional ranges
    IDLE_CPU_ARRAY=()
    IFS=',' read -ra _raw_idle <<< "$IDLE_CPUS"
    for _token in "${_raw_idle[@]}"; do
        if [[ "$_token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            for (( _c=${BASH_REMATCH[1]}; _c<=${BASH_REMATCH[2]}; _c++ )); do
                IDLE_CPU_ARRAY+=("$_c")
            done
        elif [[ "$_token" =~ ^[0-9]+$ ]]; then
            IDLE_CPU_ARRAY+=("$_token")
        else
            echo "ERROR: Unrecognised token '$_token' in IDLE_CPUS='$IDLE_CPUS'"
            exit 1
        fi
    done
    (( ${#IDLE_CPU_ARRAY[@]} > 0 )) || { echo "ERROR: IDLE_CPUS parsed to empty list"; exit 1; }

    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]    || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    if [[ "$IRQ_CPU" == "$WORKLOAD_CPU" ]]; then
        echo "ERROR: IRQ_CPU ($IRQ_CPU) and WORKLOAD_CPU ($WORKLOAD_CPU) cannot be the same core."
        exit 1
    fi

    # ── Validate FREQUENCY ────────────────────────────────────────────────────
    [[ "$FREQUENCY" =~ ^[0-9]+$ ]] || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    IRQ_AFFINITY_MASK=$(printf '%x' $(( 1 << IRQ_CPU )))
    local num_cpus
    num_cpus=$(nproc --all)
    ALL_CPU_MASK=$(printf '%x' $(( (1 << num_cpus) - 1 )))

    # ── Read hardware frequency limits for restore ────────────────────────────
    local cpufreq_dir="/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq"
    if [[ -r "${cpufreq_dir}/cpuinfo_min_freq" && -r "${cpufreq_dir}/cpuinfo_max_freq" ]]; then
        HW_FREQ_MIN_KHZ=$(cat "${cpufreq_dir}/cpuinfo_min_freq")
        HW_FREQ_MAX_KHZ=$(cat "${cpufreq_dir}/cpuinfo_max_freq")
        HW_FREQ_MIN_MHZ=$(( HW_FREQ_MIN_KHZ / 1000 ))
        HW_FREQ_MAX_MHZ=$(( HW_FREQ_MAX_KHZ / 1000 ))
    else
        echo "WARNING: Cannot read cpuinfo_{min,max}_freq for cpu${WORKLOAD_CPU}."
        echo "  Falling back to FREQUENCY_MIN=${FREQUENCY_MIN:-400} and FREQUENCY_MAX=${FREQUENCY_MAX:-4100} from .env."
        HW_FREQ_MIN_MHZ="${FREQUENCY_MIN:-400}"
        HW_FREQ_MAX_MHZ="${FREQUENCY_MAX:-4100}"
    fi
}

# ─── Functions ────────────────────────────────────────────────────────────────

_estimate_minutes() {
    local n=$1
    local per_version=$(( n * (STABILIZE + STRESS_DURATION) ))
    local total=$(( NUM_VERSIONS * per_version + WARMUP_DURATION * NUM_VERSIONS + NUM_VERSIONS * STABILIZE ))
    local total=$(( WARMUP_DURATION + experiments ))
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

    # Pin all IRQs to IRQ_CPU (irqbalance is already stopped above)
    for f in /proc/irq/*/smp_affinity; do
        echo "$IRQ_AFFINITY_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done

    # Lock workload core frequency for reproducibility
    echo "  Locking CPU ${WORKLOAD_CPU} to ${FREQUENCY} MHz (FREQUENCY from .env)"
    cpupower frequency-set -g performance -u "${FREQUENCY}MHz" -d "${FREQUENCY}MHz"

    echo "System tuned. Settling 10s..."
    sleep 10
}

_restore_noise() {
    echo "=== Restoring system ==="

    echo 2 | sudo tee /proc/sys/kernel/randomize_va_space >/dev/null
    echo 0 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true
    cpupower idle-set --enable-all 2>/dev/null || true
    # Restore frequency to hardware limits (read from cpuinfo_{min,max}_freq at startup).
    echo "  Restoring CPU frequency limits: ${HW_FREQ_MIN_MHZ} MHz – ${HW_FREQ_MAX_MHZ} MHz"
    cpupower frequency-set -g performance \
        -d "${HW_FREQ_MIN_MHZ}MHz" \
        -u "${HW_FREQ_MAX_MHZ}MHz" 2>/dev/null || true

    # Restore IRQ affinity to all logical CPUs
    for f in /proc/irq/*/smp_affinity; do
        echo "$ALL_CPU_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done

    for svc in "${NOISY_SERVICES[@]}"; do
        sudo systemctl start "$svc" 2>/dev/null || true
    done

    echo "Restored. Consider rebooting for full cleanliness."
}

_init_dirs() {
    mkdir -p ./data/consumer ./data/socket ./data/host ./data/overhead

    echo "Cleaning up timestamp files and energy data..."
    printf 'start,stressor,disabled,enabled,stopped\n' > ./data/timestamps.csv
    > ./data/energy.json
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

_warmup() {
    echo "=== Warmup (${WARMUP_DURATION}s, results discarded) ==="
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "${WARMUP_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    echo "Warmup complete. Settling ${STABILIZE}s..."
    sleep "${STABILIZE}"
}

_run_experiment() {
    local experiment_index=$1

    echo "=== Experiment ${experiment_index} ==="

    local TS_START TS_STRESSOR TS_DISABLED TS_ENABLED TS_STOPPED
    TS_START=$(date +%s)

    echo "  Stabilizing ${STABILIZE}s..."
    sleep "${STABILIZE}"

    echo "  Launching stress-ng on CPU ${WORKLOAD_CPU}..."
    TS_STRESSOR=$(date +%s)
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "${STRESS_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid=$!

    echo "  Stabilizing ${STABILIZE}s..."
    sleep "${STABILIZE}"

    # Step 1: disable C-states on idle cores → baseline (C-states off)
    echo "  Disabling C-states on idle cores (${IDLE_CPU_ARRAY[*]})..."
    TS_DISABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done

    echo "  Stabilizing ${STABILIZE}s..."
    sleep "${STABILIZE}"

    # Step 2: re-enable C-states → dynamic C-state transition
    echo "  Enabling C-states..."
    TS_ENABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    wait "$stress_pid" 2>/dev/null || true
    TS_STOPPED=$(date +%s)
    printf '%s,%s,%s,%s,%s\n' "$TS_START" "$TS_STRESSOR" "$TS_DISABLED" "$TS_ENABLED" "$TS_STOPPED" >> ./data/timestamps.csv
    echo "  Experiment ${experiment_index} done."
}

_run_plots() {
    local extra_args=("$@")
    echo "=== Generating plots ==="
    local data_dir="data"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/socket" \
        --output "$data_dir/consumption_socket.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/consumer" \
        --output "$data_dir/consumption_consumer.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/host" \
        --output "$data_dir/consumption_host.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/overhead" \
        --output "$data_dir/consumption_overhead.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    for core_dir in "$data_dir/cores/"/*/; do
        [[ -d "$core_dir" ]] || continue
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --output "$core_dir/consumption.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    echo "Plots done. Results in ./data/"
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
echo "  Scaphandre Test — ${N} experiment(s)"
printf "  Estimated total time: ~%d minutes\n" "$ESTIMATED"
echo "  CPU topology: WORKLOAD=${WORKLOAD_CPU}  IDLE=${IDLE_CPU_ARRAY[*]}  IRQ_SINK=${IRQ_CPU}"
echo "  Frequency: ${FREQUENCY} MHz (restore range: ${HW_FREQ_MIN_MHZ}–${HW_FREQ_MAX_MHZ} MHz)"
echo "  Timings: STRESS=${STRESS_DURATION}s  STABILIZE=${STABILIZE}s  WARMUP=${WARMUP_DURATION}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

_check_prerequisites
_reduce_noise

echo "Initializing structure..."
_init_dirs

_warmup

echo "Starting energy measurement tool (once for all experiments)..."
./bin/scaphandre -vvvv json --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
scaphandre_pid=$!
echo "Scaphandre started with PID: ${scaphandre_pid}. Initializing 2s..."
sleep 2

for i in $(seq 1 "$N"); do
    _run_experiment "$i"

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

_run_plots

echo ""
echo "Done. Results in ./data/"
echo "Re-plot anytime:  ./test.sh plot [extra-args]"
