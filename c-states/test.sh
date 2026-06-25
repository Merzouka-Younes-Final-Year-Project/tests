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

# ── Timing defaults (overridden by .env) ─────────────────────────────────────
PRE_STRESS=60        # idle window before/after stressor (seconds)
OBSERVATION=60       # each in-stress observation window (seconds)
WARMUP_DURATION=300  # warm-up duration before experiments (seconds)
FREQUENCY=2000       # workload core locked frequency (MHz)

# ── Derived (do not set in .env) ─────────────────────────────────────────────
# STRESS_DURATION = OBSERVATION * 3  (computed after .env load)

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

    # ── Derive STRESS_DURATION from OBSERVATION ───────────────────────────────
    STRESS_DURATION=$(( OBSERVATION * 3 ))

    # ── Parse IDLE_CPUS: isolcpus-style comma-separated list with optional ranges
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

    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]     || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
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

    # ── Intel uncore frequency paths (optional) ───────────────────────────────
    UNCORE_MAX_PATHS=()
    UNCORE_MIN_PATHS=()
    local uncore_base="/sys/devices/system/cpu/intel_uncore_frequency"
    if [[ -d "$uncore_base" ]]; then
        while IFS= read -r -d '' pkg_dir; do
            local max_f="${pkg_dir}/max_freq_khz"
            local min_f="${pkg_dir}/min_freq_khz"
            [[ -w "$max_f" && -w "$min_f" ]] && {
                UNCORE_MAX_PATHS+=("$max_f")
                UNCORE_MIN_PATHS+=("$min_f")
            }
        done < <(find "$uncore_base" -mindepth 1 -maxdepth 1 -type d -print0 2>/dev/null)
    fi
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
    sudo swapoff -a 2>/dev/null && echo "  Swap disabled." || echo "  WARNING: swapoff failed (may not have swap)."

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

    # Fix Intel uncore frequency to max (eliminates DRAM/ring bus power variance)
    if (( ${#UNCORE_MAX_PATHS[@]} > 0 )); then
        echo "  Fixing Intel uncore frequency to maximum..."
        for i in "${!UNCORE_MAX_PATHS[@]}"; do
            local hw_max
            hw_max=$(cat "${UNCORE_MIN_PATHS[$i]/min/initial_max}" 2>/dev/null \
                     || cat "${UNCORE_MAX_PATHS[$i]}" 2>/dev/null)
            echo "$hw_max" | sudo tee "${UNCORE_MAX_PATHS[$i]}" >/dev/null
            echo "$hw_max" | sudo tee "${UNCORE_MIN_PATHS[$i]}" >/dev/null
        done
    fi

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
    sudo swapon -a 2>/dev/null || true
    cpupower idle-set --enable-all 2>/dev/null || true
    echo "  Restoring CPU frequency limits: ${HW_FREQ_MIN_MHZ} MHz – ${HW_FREQ_MAX_MHZ} MHz"
    cpupower frequency-set -g performance \
        -d "${HW_FREQ_MIN_MHZ}MHz" \
        -u "${HW_FREQ_MAX_MHZ}MHz" 2>/dev/null || true

    # Restore uncore frequency range
    if (( ${#UNCORE_MAX_PATHS[@]} > 0 )); then
        for i in "${!UNCORE_MAX_PATHS[@]}"; do
            local hw_min hw_max
            hw_min=$(cat "${UNCORE_MIN_PATHS[$i]/min/initial_min}" 2>/dev/null || echo 0)
            hw_max=$(cat "${UNCORE_MAX_PATHS[$i]/max/initial_max}" 2>/dev/null || echo 0)
            [[ "$hw_max" =~ ^[0-9]+$ ]] && echo "$hw_max" | sudo tee "${UNCORE_MAX_PATHS[$i]}" >/dev/null
            [[ "$hw_min" =~ ^[0-9]+$ ]] && echo "$hw_min" | sudo tee "${UNCORE_MIN_PATHS[$i]}" >/dev/null
        done
    fi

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
    printf 'start,stressor,disabled,enabled,stopped,post_stop\n' > ./data/timestamps.csv
    > ./data/energy.json
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

_warmup() {
    echo "=== Warmup (${WARMUP_DURATION}s, results discarded) ==="
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
    taskset -c "${WORKLOAD_CPU}" \
        ../stress-ng \
        -c 1 -t "${WARMUP_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    echo "Warmup complete."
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
    taskset -c "${WORKLOAD_CPU}" \
        ../stress-ng \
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
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/socket" \
        --metrics consumption,activation,idle,background \
        --output "$data_dir/consumption_socket.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/socket" \
        --metrics core_domain_consumption,core_domain_background \
        --output "$data_dir/consumption_core_domain.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/consumer" \
        --metrics consumption \
        --output "$data_dir/consumption_consumer.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/host" \
        --metrics consumption,activation,idle,background \
        --output "$data_dir/consumption_host.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/overhead" \
        --metrics consumption \
        --output "$data_dir/consumption_overhead.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/expected" \
        --metrics expected,consumption \
        --output "$data_dir/consumption_expected.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    for core_dir in "$data_dir/cores/"/*/; do
        [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics consumption \
            --output "$core_dir/consumption.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics proportion \
            --output "$core_dir/proportion.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics coefficient \
            --output "$core_dir/coefficient.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics coefficient_diff,power_change_microwatts \
            --output "$core_dir/coef_diff_vs_power_change.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" --input-dir "$core_dir" \
            --metrics proportion_ratio \
            --y-label "Ratio" \
            --output "$core_dir/proportion_ratio.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/cores/agg" \
        --metrics avg_proportion_ratio \
        --y-label "Ratio" \
        --output "$data_dir/cores/agg/avg_proportion_ratio.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" --input-dir "$data_dir/cores_sum" \
        --metrics cores_sum,reference \
        --output "$data_dir/consumption_cores_sum.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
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

_warmup

echo "Starting energy measurement tool (once for all experiments)..."
./bin/scaphandre -vvvv json --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
scaphandre_pid=$!
echo "Scaphandre started with PID: ${scaphandre_pid}. Initializing 2s..."
sleep 2

for i in $(seq 1 "$N"); do
    _run_experiment "$i"
done

echo "Stopping energy measurement tool..."
kill "$scaphandre_pid" 2>/dev/null || true
wait "$scaphandre_pid" 2>/dev/null || true

echo "All experiments complete. Extracting data..."
./extract.sh

_restore_noise

_run_plots

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" data/

echo ""
echo "Done. Results in ./data/"
echo "Re-plot anytime:  ./test.sh plot [extra-args]"
