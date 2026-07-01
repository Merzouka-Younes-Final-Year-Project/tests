# ─────────────────────────────────────────────────────────────────────────────
# common.sh — Shared plumbing for measurement test scripts
#
# Source from each script:
#   source "$(dirname "$0")/common.sh"
#
# Provides: defaults, NOISY_SERVICES, env helpers, prerequisite checks,
# system noise reduction/restore, warmup, archive.
# ─────────────────────────────────────────────────────────────────────────────

# ── Timing defaults (overridden by .env) ─────────────────────────────────────
PRE_STRESS=60
OBSERVATION=60
WARMUP_DURATION=300
FREQUENCY=2000

# ── Noisy services stopped/restarted around experiments ──────────────────────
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

# ─── Environment helpers ──────────────────────────────────────────────────────

# Parse IDLE_CPUS (comma+range string) into IDLE_CPU_ARRAY
_parse_idle_cpus() {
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
}

# Compute IRQ_AFFINITY_MASK and ALL_CPU_MASK from IRQ_CPU
_compute_masks() {
    IRQ_AFFINITY_MASK=$(printf '%x' $(( 1 << IRQ_CPU )))
    local num_cpus
    num_cpus=$(nproc --all)
    ALL_CPU_MASK=$(printf '%x' $(( (1 << num_cpus) - 1 )))
}

# Read hardware frequency min/max for a given CPU into HW_FREQ_{MIN,MAX}_{KHZ,MHZ}
_read_hw_freq() {
    local cpu=$1
    local cpufreq_dir="/sys/devices/system/cpu/cpu${cpu}/cpufreq"
    if [[ -r "${cpufreq_dir}/cpuinfo_min_freq" && -r "${cpufreq_dir}/cpuinfo_max_freq" ]]; then
        HW_FREQ_MIN_KHZ=$(cat "${cpufreq_dir}/cpuinfo_min_freq")
        HW_FREQ_MAX_KHZ=$(cat "${cpufreq_dir}/cpuinfo_max_freq")
        HW_FREQ_MIN_MHZ=$(( HW_FREQ_MIN_KHZ / 1000 ))
        HW_FREQ_MAX_MHZ=$(( HW_FREQ_MAX_KHZ / 1000 ))
    else
        echo "WARNING: Cannot read cpuinfo_{min,max}_freq for cpu${cpu}."
        echo "  Falling back to FREQUENCY_MIN=${FREQUENCY_MIN:-400} and FREQUENCY_MAX=${FREQUENCY_MAX:-4100} from .env."
        HW_FREQ_MIN_MHZ="${FREQUENCY_MIN:-400}"
        HW_FREQ_MAX_MHZ="${FREQUENCY_MAX:-4100}"
    fi
}

# ─── Prerequisite checks ──────────────────────────────────────────────────────

_check_isolcpus() {
    local isolated nohz
    local hint_cpu="${1:-${WORKLOAD_CPU}}"
    isolated=$(cat /sys/devices/system/cpu/isolated 2>/dev/null | tr -d '\n' || true)
    nohz=$(cat /sys/devices/system/cpu/nohz_full 2>/dev/null | tr -d '\n' || true)
    if [[ -z "$isolated" ]] || [[ -z "$nohz" ]]; then
        echo "ERROR: isolcpus/nohz_full not configured."
        echo "  Add to GRUB_CMDLINE_LINUX in /etc/default/grub:"
        echo "    isolcpus=${hint_cpu} nohz_full=${hint_cpu} rcu_nocbs=${hint_cpu}"
        echo "  Then: sudo grub2-mkconfig -o /boot/grub2/grub.cfg && reboot"
        exit 1
    fi
}

_check_governor() {
    local governor available
    governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null || true)
    available=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors 2>/dev/null || true)
    if ! echo "$available" | grep -qw userspace; then
        echo "ERROR: userspace governor not supported (driver: ${governor:-unknown})."
        echo "  Add 'intel_pstate=disable' to GRUB_CMDLINE_LINUX in /etc/default/grub:"
        echo "    isolcpus=${WORKLOAD_CPU} nohz_full=${WORKLOAD_CPU} rcu_nocbs=${WORKLOAD_CPU} intel_pstate=disable"
        echo "  Then: sudo grub-mkconfig -o /boot/grub2/grub.cfg && reboot"
        exit 1
    fi
}

# ─── System noise reduction / restore ─────────────────────────────────────────

_reduce_noise() {
    echo "=== Reducing system noise ==="
    for svc in "${NOISY_SERVICES[@]}"; do
        sudo systemctl stop "$svc" 2>/dev/null || true
    done
    sudo swapoff -a
    echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
    echo 0 | sudo tee /proc/sys/kernel/randomize_va_space >/dev/null
    echo userspace | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor >/dev/null
    echo 1 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true
    if command -v brightnessctl &>/dev/null; then
        brightnessctl set "10%" 2>/dev/null || true
        pkill -SIGRTMIN+1 i3blocks 2>/dev/null || true
    fi
    for f in /proc/irq/*/smp_affinity; do
        echo "$IRQ_AFFINITY_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
    echo "  Locking CPU ${WORKLOAD_CPU} to ${FREQUENCY} MHz"
    cpupower frequency-set -g userspace -u "${FREQUENCY}MHz" -d "${FREQUENCY}MHz"
    echo "System tuned. Settling 10s..."
    sleep 10
}

_restore_noise() {
    echo "=== Restoring system ==="
    echo 2 | sudo tee /proc/sys/kernel/randomize_va_space >/dev/null
    echo 0 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true
    cpupower idle-set --enable-all 2>/dev/null || true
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
    sudo swapon -a
    echo "Restored. Consider rebooting for full cleanliness."
}

# ─── Warmup ───────────────────────────────────────────────────────────────────

_warmup() {
    echo "=== Warmup (${WARMUP_DURATION}s, results discarded) ==="
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "${WARMUP_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    echo "Warmup complete."
}

# ─── Archive existing data / results ──────────────────────────────────────────

_archive_all_existing() {
    local base=$1
    local data_dir="${base}/data"
    local results_dir="${base}/results"
    local archive_dir="${base}/archive"

    if [[ ! -d "$data_dir" && ! -d "$results_dir" ]]; then
        return 0
    fi

    local ts
    ts=$(date +%Y%m%d_%H%M%S)
    local archive_base="${archive_dir}/${ts}"

    if [[ -d "$data_dir" ]]; then
        mkdir -p "$archive_base"
        mv "$data_dir" "${archive_base}/data"
        echo "  Archived all data → ${archive_base}/data/"
    fi

    if [[ -d "$results_dir" ]]; then
        mkdir -p "$archive_base"
        mv "$results_dir" "${archive_base}/results"
        echo "  Archived all results → ${archive_base}/results/"
    fi
}

PID_RETRIEVAL=3
_record_stressor_pid() {
    local tag=$1
    local cpu=${2:-}
    local pid=""

    if [[ -n "$cpu" ]]; then
        while [[ -z "$pid" ]]; do
            for _candidate in $(pgrep -f "stress-ng-cpu" 2>/dev/null); do
                local _ppid
                _ppid=$(awk '{print $4}' "/proc/$_candidate/stat" 2>/dev/null) || continue
                
                # Optimized lookups
                if tr '\0' ' ' < "/proc/$_ppid/cmdline" 2>/dev/null | grep -q "taskset ${cpu}"; then
                    pid=$_candidate
                    break
                fi
            done
            
            [[ -z "$pid" ]] && sleep 0.1
        done
    fi

    if [[ -z "$pid" ]]; then
        pid=$(pgrep -f "stress-ng-cpu" | head -n 1)
    fi

    if [[ -n "$pid" ]]; then
        echo "$pid" >> "./data/${tag}.txt"
    else
        echo "WARNING: no stress-ng-cpu PID found" >&2
    fi

}
