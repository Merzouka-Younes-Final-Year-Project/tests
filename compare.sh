#!/bin/bash

# ─────────────────────────────────────────────────────────────────────────────
# compare.sh — Unified Scaphandre version comparison script
#
# Usage:
#   ./compare.sh <N>          Run N experiments per version (full pipeline)
#   ./compare.sh plot [ARGS]  Re-generate plots only, passing ARGS to plotter
#
# CPU topology and experiment parameters are read from .env
# (copy .env.example and configure per system).
#
# Required variables:
#   WORKLOAD_CPU      — single logical CPU for the stressor (isolcpus target)
#   IDLE_CPUS         — comma-separated logical CPUs to hold idle (C-state targets)
#   IRQ_CPU           — single logical CPU to receive all pinned IRQs
#
# Optional variables (defaults shown):
#   FREQUENCY         — fixed CPU frequency for experiment core in MHz (default: 2000)
#   STRESS_DURATION   — duration of each stress phase in seconds (default: 180)
#   STABILIZE         — settling/cooldown time in seconds (default: 60)
#   WARMUP_DURATION   — warmup phase duration in seconds (default: 300)
#   SEED              — RNG seed for schedule randomisation (default: 42)
#   DIVIDER           — scale factor applied to all durations (default: 1)
#
# NOTE: 30 experiments per version is strongly recommended for statistical
#       reliability. Estimated time for N=30: ~330 minutes (~5.5 hours).
# ─────────────────────────────────────────────────────────────────────────────

NUM_VERSIONS=2

# These defaults are overridden by .env values when set.
DIVIDER=1
SEED=42
STRESS_DURATION=180
STABILIZE=60
WARMUP_DURATION=300
FREQUENCY=2000

# Services stopped before experiments to eliminate polling/IRQ noise.
# Restarted after. Ordered: irqbalance first (it fights our IRQ pinning).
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

    # ── Required variables ────────────────────────────────────────────────────
    for var in WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || {
            echo "ERROR: $var is not set in .env"
            exit 1
        }
    done


    # ── Optional overrides from .env (defaults set above) ────────────────────
    # DIVIDER, SEED, STRESS_DURATION, STABILIZE, WARMUP_DURATION, FREQUENCY
    # are already set to defaults; source "$env_file" above may have overridden them.
    # Apply DIVIDER scaling now (only if durations were not set directly in .env).
    # If DIVIDER != 1 and individual durations were NOT overridden in .env,
    # scale the defaults. To keep things predictable we always apply DIVIDER
    # to whatever the current values are after sourcing .env.
    if (( DIVIDER != 1 )); then
        STRESS_DURATION=$(( STRESS_DURATION / DIVIDER ))
        STABILIZE=$(( STABILIZE / DIVIDER ))
        WARMUP_DURATION=$(( WARMUP_DURATION / DIVIDER ))
    fi

    # ── Optional overrides from .env (defaults set above) ────────────────────
    # DIVIDER, SEED, STRESS_DURATION, STABILIZE, WARMUP_DURATION, FREQUENCY
    # are already set to defaults; source "$env_file" above may have overridden them.
    # Apply DIVIDER scaling now (only if durations were not set directly in .env).
    # If DIVIDER != 1 and individual durations were NOT overridden in .env,
    # scale the defaults. To keep things predictable we always apply DIVIDER
    # to whatever the current values are after sourcing .env.
    if (( DIVIDER != 1 )); then
        STRESS_DURATION=$(( STRESS_DURATION / DIVIDER ))
        STABILIZE=$(( STABILIZE / DIVIDER ))
        WARMUP_DURATION=$(( WARMUP_DURATION / DIVIDER ))
    fi

    # ── Parse IDLE_CPUS ───────────────────────────────────────────────────────
    # Accepts isolcpus-style comma-separated list (e.g. "1,3" or "5-7,9").
    # Expand ranges then collect into array.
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

    # ── Validate CPU identifiers ──────────────────────────────────────────────
    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]      || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    if [[ "$IRQ_CPU" == "$WORKLOAD_CPU" ]]; then
        echo "ERROR: IRQ_CPU ($IRQ_CPU) and WORKLOAD_CPU ($WORKLOAD_CPU) cannot be the same core."
        exit 1
    fi

    # ── Validate FREQUENCY ────────────────────────────────────────────────────
    [[ "$FREQUENCY" =~ ^[0-9]+$ ]] || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    # ── Precompute affinity masks ─────────────────────────────────────────────
    IRQ_AFFINITY_MASK=$(printf '%x' $(( 1 << IRQ_CPU )))
    local num_cpus
    num_cpus=$(nproc --all)
    ALL_CPU_MASK=$(printf '%x' $(( (1 << num_cpus) - 1 )))

    # ── Read hardware frequency limits for restore ────────────────────────────
    # cpuinfo_{min,max}_freq are reported by the driver as the hardware limits —
    # they are never altered by userspace and are the closest thing to "factory
    # defaults" that cpupower exposes.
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
    local per_version=$(( n * (2 * STABILIZE + STRESS_DURATION) + (n - 1) * STABILIZE ))
    local total=$(( NUM_VERSIONS * per_version + WARMUP_DURATION * NUM_VERSIONS + STABILIZE ))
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
        echo "$IRQ_AFFINITY_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done

    # Lock experiment core to the configured frequency.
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

    # Restore frequency to hardware limits (read from cpuinfo_{min,max}_freq at
    # startup; fall back to FREQUENCY_MIN / FREQUENCY_MAX from .env if sysfs
    # was unavailable).
    echo "  Restoring CPU frequency limits: ${HW_FREQ_MIN_MHZ} MHz – ${HW_FREQ_MAX_MHZ} MHz"
    cpupower frequency-set -g performance \
        -d "${HW_FREQ_MIN_MHZ}MHz" \
        -u "${HW_FREQ_MAX_MHZ}MHz" 2>/dev/null || true

    for f in /proc/irq/*/smp_affinity; do
        echo "$ALL_CPU_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done

    for svc in "${NOISY_SERVICES[@]}"; do
        sudo systemctl start "$svc" 2>/dev/null || true
    done

    echo "Restored. Consider rebooting for full cleanliness."
}

_init_dirs() {
    for v in 1 2; do
        mkdir -p "versions/$v/socket" "versions/$v/consumer" "versions/$v/host" "versions/$v/overhead" "versions/$v/cores"
    done
    mkdir -p data/socket data/consumer data/host data/overhead
}

_reset_data() {
    printf 'start,disabled,stressor,enabled,stopped\n' > data/timestamps.csv
    > data/energy.json
    rm -f data/socket/*.json data/consumer/*.json data/host/*.json data/overhead/*.json 2>/dev/null || true
    rm -rf data/cores
}

_warmup() {
    echo "=== Warmup (${WARMUP_DURATION}s, results discarded) ==="
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "${WARMUP_DURATION}s" --cpu-method prime -q
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    echo "Warmup complete. Settling ${STABILIZE}s..."
    sleep "${STABILIZE}"
}

_run_experiment() {
    local idx=$1
    echo "  [exp ${idx}] start"

    local TS_START TS_DISABLED TS_STRESSOR TS_ENABLED TS_STOPPED
    TS_START=$(date +%s)

    echo "  [exp ${idx}] waiting ${STABILIZE}s"
    sleep "${STABILIZE}"

    echo "  [exp ${idx}] disabling C-states on idle cores (${IDLE_CPU_ARRAY[*]})"
    TS_DISABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done

    echo "  [exp ${idx}] stabilizing ${STABILIZE}s"
    sleep "${STABILIZE}"

    echo "  [exp ${idx}] launching stress-ng on CPU ${WORKLOAD_CPU}"
    TS_STRESSOR=$(date +%s)
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "${STRESS_DURATION}s" --cpu-method prime -q &
    local stress_pid=$!

    sleep "${STABILIZE}"

    echo "  [exp ${idx}] enabling C-states (paper Step 2 transition)"
    TS_ENABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    wait "$stress_pid" 2>/dev/null || true
    TS_STOPPED=$(date +%s)
    printf '%s,%s,%s,%s,%s\n' "$TS_START" "$TS_DISABLED" "$TS_STRESSOR" "$TS_ENABLED" "$TS_STOPPED" >> data/timestamps.csv
    echo "  [exp ${idx}] done"
}

_run_plots() {
    local extra_args=("$@")
    echo "=== Generating plots ==="
    for v in 1 2; do
        local dir="versions/$v"
        [[ -d "$dir" ]] || { echo "  Skipping v$v (no data)"; continue; }
        echo "  Version $v..."
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/socket" \
            --output "$dir/consumption_socket.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/consumer" \
            --output "$dir/consumption_consumer.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/host" \
            --output "$dir/consumption_host.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/overhead" \
            --output "$dir/consumption_overhead.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        for core_dir in "$dir/cores/"/*/; do
            [[ -d "$core_dir" ]] || continue
            core_id=$(basename "$core_dir")
            venv/bin/python scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --output "$core_dir/consumption.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
        done
        echo "  → versions/$v/consumption_{socket,consumer,host,overhead}.png + cores/*/consumption.png"
    done
    echo "Plots done."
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
    echo "Usage: $0 <N>  or  $0 plot [plot-args]"
    exit 1
fi

ESTIMATED=$(_estimate_minutes "$N")
TIME_30=$(_estimate_minutes 30)

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Scaphandre Comparison — ${N} experiment(s) per version"
printf "  Estimated total time: ~%d minutes\n" "$ESTIMATED"
echo "  CPU topology: WORKLOAD=${WORKLOAD_CPU}  IDLE=${IDLE_CPU_ARRAY[*]}  IRQ_SINK=${IRQ_CPU}"
echo "  Frequency: ${FREQUENCY} MHz (restore range: ${HW_FREQ_MIN_MHZ}–${HW_FREQ_MAX_MHZ} MHz)"
echo "  Timings: STRESS=${STRESS_DURATION}s  STABILIZE=${STABILIZE}s  WARMUP=${WARMUP_DURATION}s  SEED=${SEED}"
if (( N < 30 )); then
    echo ""
    echo "  ⚠  30 experiments per version is strongly recommended for"
    echo "     statistical reliability (sufficient for CLT + outlier"
    echo "     rejection). Estimated time for N=30: ~${TIME_30} min (~$(( TIME_30 / 60 ))h)."
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 4

_check_prerequisites

TS=$(date +%Y%m%d_%H%M%S)
for v in 1 2; do
    if compgen -G "versions/$v" >/dev/null 2>&1; then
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
echo "(Each version appears ${N} times; ordering affects thermal/idle history)"
echo ""

v1_slots=()
v2_slots=()
slot=0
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

    ./bin/scaphandre -vvvv json \
        --process-regex "^stress-ng.+|scaphandre" \
        --file ./data/energy.json \
        2> "./versions/$v/log" &
    SC_PID=$!
    echo "Scaphandre PID ${SC_PID}. Initializing 2s..."
    sleep 2

    if (( v == 1 )); then
        slots=("${v1_slots[@]}")
    else
        slots=("${v2_slots[@]}")
    fi

    exp_idx=0
    for slot in "${slots[@]}"; do
        exp_idx=$(( exp_idx + 1 ))
        echo ""
        echo "Version $v — experiment ${exp_idx}/${N} (was global slot ${slot})"
        _run_experiment "${exp_idx}"

        if (( exp_idx < N )); then
            echo "  Inter-experiment rest: ${STABILIZE}s..."
            sleep "${STABILIZE}"
        fi
    done

    echo ""
    echo "Stopping scaphandre..."
    kill "$SC_PID" 2>/dev/null || true
    wait "$SC_PID" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    echo "Saving version $v results..."
    cp data/timestamps.csv data/energy.json \
        "versions/$v/" 2>/dev/null || true
    cp data/socket/*.json  "versions/$v/socket/"  2>/dev/null || true
    cp data/consumer/*.json "versions/$v/consumer/" 2>/dev/null || true
    cp data/host/*.json    "versions/$v/host/"    2>/dev/null || true
    cp data/overhead/*.json "versions/$v/overhead/" 2>/dev/null || true
    for core_dir in data/cores/*/; do
        core_id=$(basename "$core_dir")
        mkdir -p "versions/$v/cores/$core_id"
        cp "$core_dir"*.json "versions/$v/cores/$core_id/" 2>/dev/null || true
    done

    _restore_noise

    if (( v == 1 )); then
        echo "Version 1 done. Settling ${STABILIZE}s before version 2..."
        sleep "${STABILIZE}"
    fi
done

echo ""
echo "════════════════════════════════════════════════════"
echo "  Generating plots"
echo "════════════════════════════════════════════════════"
_run_plots

echo ""
echo "Done. Results in versions/1/ and versions/2/"
echo "Re-plot anytime:  ./compare.sh plot [extra-args]"
