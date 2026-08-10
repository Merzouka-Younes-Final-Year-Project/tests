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

# Read the available CPU frequency steps (from `cpupower frequency-info`) into
# FREQS_AVAILABLE_MHZ (ascending, MHz), with FREQ_MIN_MHZ / FREQ_MAX_MHZ set to
# the lowest/highest step. Errors out if they cannot be determined.
_read_available_freqs() {
    FREQS_AVAILABLE_MHZ=()
    local line
    line=$(cpupower frequency-info 2>/dev/null | sed -n 's/.*available frequency steps: *//p' | head -1)
    [[ -n "$line" ]] || {
        echo "ERROR: could not read 'available frequency steps' from cpupower frequency-info."
        return 1
    }
    local freqs
    freqs=$(echo "$line" | tr ',' '\n' | awk '
        { v = $1 * 1; if ($2 == "GHz") v *= 1000; if (v > 0) printf "%d\n", v }' | sort -un)
    [[ -n "$freqs" ]] || { echo "ERROR: no frequencies parsed from cpupower frequency-info"; return 1; }
    while IFS= read -r f; do
        FREQS_AVAILABLE_MHZ+=("$f")
    done <<< "$freqs"
    FREQ_MIN_MHZ="${FREQS_AVAILABLE_MHZ[0]}"
    FREQ_MAX_MHZ="${FREQS_AVAILABLE_MHZ[${#FREQS_AVAILABLE_MHZ[@]}-1]}"
    echo "  Available frequencies: ${FREQS_AVAILABLE_MHZ[*]} MHz"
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

# ─── Turbo boost helpers ─────────────────────────────────────────────────────

# MSR used to disable/enable Intel Turbo Boost at the hardware level.
# Bit 38 of IA32_MISC_ENABLE (MSR 0x1a0): set = turbo disabled, clear = turbo enabled.
readonly _MSR_IA32_MISC_ENABLE=0x1a0
readonly _MSR_TURBO_DISABLE_BIT=$((1 << 38))

_get_scaling_driver() {
    cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null || echo "unknown"
}

_turbo_boost_supported() {
    cpupower frequency-info 2>/dev/null | grep -A2 "boost state support" | grep -q "Supported: yes"
}

_turbo_boost_active() {
    cpupower frequency-info 2>/dev/null | grep -A2 "boost state support" | grep -q "Active: yes"
}

_disable_turbo_boost_msr() {
    if ! command -v rdmsr &>/dev/null || ! command -v wrmsr &>/dev/null; then
        echo "ERROR: turbo boost is still active but rdmsr/wrmsr are not available"
        exit 1
    fi

    if [[ ! -e /dev/cpu/0/msr ]]; then
        sudo modprobe msr || {
            echo "ERROR: failed to load msr kernel module"
            exit 1
        }
    fi
    if [[ ! -e /dev/cpu/0/msr ]]; then
        echo "ERROR: /dev/cpu/0/msr not available after loading msr module"
        exit 1
    fi

    local cpu val dec new_val
    local max_cpu
    max_cpu=$(($(nproc --all) - 1))
    echo "    Disabling turbo boost via MSR IA32_MISC_ENABLE bit 38 on CPUs 0..${max_cpu}"
    for cpu in $(seq 0 "$max_cpu"); do
        val=$(sudo rdmsr -p"$cpu" "$_MSR_IA32_MISC_ENABLE" 2>/dev/null) || {
            echo "ERROR: failed to read MSR $_MSR_IA32_MISC_ENABLE on CPU $cpu"
            exit 1
        }
        dec=$((0x$val))
        new_val=$((dec | _MSR_TURBO_DISABLE_BIT))
        sudo wrmsr -p "$cpu" "$_MSR_IA32_MISC_ENABLE" "0x$(printf '%x' "$new_val")" || {
            echo "ERROR: failed to write MSR $_MSR_IA32_MISC_ENABLE on CPU $cpu"
            exit 1
        }
    done
}

_enable_turbo_boost_msr() {
    if ! command -v rdmsr &>/dev/null || ! command -v wrmsr &>/dev/null; then
        return 0
    fi
    if [[ ! -e /dev/cpu/0/msr ]]; then
        return 0
    fi

    local cpu val dec new_val
    local max_cpu
    max_cpu=$(($(nproc --all) - 1))
    for cpu in $(seq 0 "$max_cpu"); do
        val=$(sudo rdmsr -p"$cpu" "$_MSR_IA32_MISC_ENABLE" 2>/dev/null) || continue
        dec=$((0x$val))
        new_val=$((dec & ~_MSR_TURBO_DISABLE_BIT))
        sudo wrmsr -p "$cpu" "$_MSR_IA32_MISC_ENABLE" "0x$(printf '%x' "$new_val")" 2>/dev/null || true
    done
}

_disable_acpi_cpufreq_boost() {
    local global_boost="/sys/devices/system/cpu/cpufreq/boost"
    local f

    # Prefer the global acpi-cpufreq boost control.
    if [[ -w "$global_boost" ]]; then
        echo 0 | sudo tee "$global_boost" >/dev/null
        return 0
    fi

    # Fall back to per-policy boost controls if the global one is absent.
    for f in /sys/devices/system/cpu/cpufreq/policy*/boost; do
        if [[ -w "$f" ]]; then
            echo 0 | sudo tee "$f" >/dev/null
            return 0
        fi
    done

    # No writable control found.
    if _turbo_boost_supported; then
        echo "ERROR: acpi-cpufreq reports turbo boost is supported but no sysfs control is available"
        exit 1
    else
        echo "    acpi-cpufreq turbo boost not supported on this system; skipping"
    fi
}

_disable_turbo_boost() {
    local driver
    driver=$(_get_scaling_driver)
    echo "  Disabling turbo boost (scaling driver: $driver)"

    case "$driver" in
        intel_pstate)
            if [[ -w /sys/devices/system/cpu/intel_pstate/no_turbo ]]; then
                echo 1 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null
            else
                echo "ERROR: intel_pstate driver active but /sys/devices/system/cpu/intel_pstate/no_turbo is not writable"
                exit 1
            fi
            ;;
        acpi-cpufreq)
            _disable_acpi_cpufreq_boost
            ;;
        unknown)
            echo "ERROR: could not determine cpufreq scaling driver"
            exit 1
            ;;
        *)
            echo "WARNING: unsupported cpufreq driver '$driver'; skipping turbo boost disable"
            ;;
    esac

    sleep 1
    if _turbo_boost_active; then
        echo "    WARNING: turbo boost still reported active; trying MSR fallback"
        _disable_turbo_boost_msr
        sleep 1
        if _turbo_boost_active; then
            echo "ERROR: turbo boost still reported active after MSR disable"
            exit 1
        fi
    fi

    echo "    Turbo boost disabled."
}

_enable_turbo_boost() {
    local driver
    driver=$(_get_scaling_driver)
    echo "  Re-enabling turbo boost (scaling driver: $driver)"

    case "$driver" in
        intel_pstate)
            if [[ -w /sys/devices/system/cpu/intel_pstate/no_turbo ]]; then
                echo 0 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null
            fi
            ;;
        acpi-cpufreq)
            local global_boost="/sys/devices/system/cpu/cpufreq/boost"
            local f
            if [[ -w "$global_boost" ]]; then
                echo 1 | sudo tee "$global_boost" >/dev/null
            else
                for f in /sys/devices/system/cpu/cpufreq/policy*/boost; do
                    if [[ -w "$f" ]]; then
                        echo 1 | sudo tee "$f" >/dev/null
                        break
                    fi
                done
            fi
            ;;
        *)
            echo "WARNING: unsupported cpufreq driver '$driver'; skipping turbo boost re-enable"
            ;;
    esac

    # Clear the MSR turbo-disable bit in case the MSR fallback was used.
    _enable_turbo_boost_msr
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
    _disable_turbo_boost
    echo userspace | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor >/dev/null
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
    _enable_turbo_boost
    cpupower idle-set --enable-all 2>/dev/null || true

    # Ensure hardware limits are populated; read them if the caller hasn't already.
    if [[ -z "${HW_FREQ_MIN_MHZ}" || -z "${HW_FREQ_MAX_MHZ}" ]]; then
        _read_hw_freq "${WORKLOAD_CPU:-0}"
    fi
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
    local stressor="./stress-ng"
    [[ -f "${SCRIPT_DIR:-}/stress-ng" ]] && stressor="${SCRIPT_DIR}/stress-ng"
    taskset -c 0 \
        "$stressor" \
        -c 1 -t "${WARMUP_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    echo "Warmup complete."
}

# ─── Archive existing data / results ──────────────────────────────────────────

# Archive an experiment base (data/ + results/, optionally under an
# experiment/ subfolder) into <base>/archive/<timestamp>/. Supports both the
# legacy layout (data/ + results/ directly under base) and the scenario layout
# (data/ + results/ under base/experiment).
_archive_all_existing() {
    local base=$1
    local ts
    ts=$(date +%Y%m%d_%H%M%S)
    local archive_base="${base}/archive/${ts}"
    local archived=0

    _archive_dir() {
        local dir=$1
        local name=$2
        if [[ -d "$dir" ]]; then
            mkdir -p "$archive_base"
            mv "$dir" "${archive_base}/${name}"
            echo "  Archived all ${name} → ${archive_base}/${name}/"
            archived=1
        fi
    }

    # Scenario layout: everything under an experiment/ subfolder.
    if [[ -d "${base}/experiment" ]]; then
        _archive_dir "${base}/experiment/data" "data"
        _archive_dir "${base}/experiment/results" "results"
    fi

    # Legacy layout: data/ + results/ directly under base.
    _archive_dir "${base}/data" "data"
    _archive_dir "${base}/results" "results"

    if (( archived )); then
        chown -R "${OWNER_USER:-$(id -un)}:${OWNER_GROUP:-$(id -gn)}" "${archive_base}" 2>/dev/null || true
    fi
}

# Run the SmartWatts formula image (CSV puller, offline replay) against a
# captured sensor-CSV directory.
#
#   _run_formula_replay <input-dir> <output-dir> <config-file> <image>
#
# <input-dir> must contain the raw sensor CSVs the config expects
# (rapl.csv, msr.csv, core.csv). Inferred PowerReports are written to
# <output-dir> using the same per-scope directory layout as the live stack.
_run_formula_replay() {
    local input_dir=$1 output_dir=$2 config_file=$3 image=$4

    [[ -d "$input_dir" ]] || { echo "ERROR: input dir not found: $input_dir"; return 1; }
    [[ -f "$config_file" ]] || { echo "ERROR: formula config not found: $config_file"; return 1; }
    [[ -n "$image" ]] || { echo "ERROR: no formula image specified"; return 1; }

    mkdir -p "$output_dir"
    chmod 777 "$output_dir"
    rm -rf "$output_dir"/*

    echo "=== Formula replay (${image}) ==="

    # Bound the replay so it always ends. A complete replay takes roughly the
    # input span (the formula paces over captured samples); add a generous
    # margin so slow model-fitting never truncates valid data.
    local span_s=0 csv csv_first csv_last
    for csv in rapl.csv msr.csv core.csv; do
        [[ -f "$input_dir/$csv" ]] || continue
        csv_first=$(awk -F, 'NR>1 && $1+0>0 {print $1; exit}' "$input_dir/$csv")
        csv_last=$(awk -F, 'NR>1 {last=$1} END {print last}' "$input_dir/$csv")
        if [[ -n "$csv_first" && -n "$csv_last" ]]; then
            span_s=$(( (csv_last - csv_first) / 1000 ))
            break
        fi
    done
    [[ "$span_s" -gt 0 ]] || span_s=3600

    local timeout_s=$(( span_s * 12 / 10 + 300 ))
    echo "  Input span: ${span_s}s → replay timeout: ${timeout_s}s"

    if ! timeout --preserve-status "$timeout_s" docker run --rm --network host \
        -v "$config_file:/config_smartwatts_csv.json:ro" \
        -v "$input_dir:/data/input:ro" \
        -v "$output_dir:/data/output" \
        "$image" --config-file /config_smartwatts_csv.json; then
        echo "WARNING: formula replay did not finish within ${timeout_s}s (bounded)."
        echo "  The output below may be incomplete; check the newest PowerReport timestamp."
    fi

    # Completion check: the newest inferred report should cover (at least
    # approximately) the newest captured sensor sample.
    local newest_output newest_report
    newest_report=$(find "$output_dir" -name PowerReport.csv -type f 2>/dev/null \
        -exec awk -F, 'NR>1 {last=$1} END {print last+0, FILENAME}' {} + \
        | sort -n | tail -1)
    newest_output=$(echo "$newest_report" | awk '{print $1}')
    if [[ -n "$newest_output" && -n "$csv_last" && "$newest_output" -lt "$csv_last" ]]; then
        echo "WARNING: inferred data is incomplete: newest report ts $newest_output ms < newest input ts $csv_last ms."
    fi

    echo "  Replay done → $output_dir"
}

PID_RETRIEVAL=3
_record_stressor_pid() {
    local tag=$1
    local cpu=${2:-}
    local pid=""
    local attempt

    if [[ -n "$cpu" ]]; then
        for attempt in $(seq 1 50); do
            for _candidate in $(pgrep -f "stress-ng-cpu" 2>/dev/null); do
                local _ppid
                _ppid=$(awk '{print $4}' "/proc/$_candidate/stat" 2>/dev/null) || continue
                # Optimized lookups
                if tr '\0' ' ' < "/proc/$_ppid/cmdline" 2>/dev/null | grep -q "taskset ${cpu}"; then
                    pid=$_candidate
                    break 2
                fi
            done

            [[ -z "$pid" ]] && sleep 0.2
        done
        if [[ -z "$pid" ]]; then
            echo "WARNING: no stress-ng-cpu worker found for CPU ${cpu} after 50 attempts" >&2
        fi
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
