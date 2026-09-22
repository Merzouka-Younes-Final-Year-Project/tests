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
    if [[ -z "${HW_FREQ_MIN_MHZ:-}" || -z "${HW_FREQ_MAX_MHZ:-}" ]]; then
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

# ─── Stress-ng cgroup lifecycle ───────────────────────────────────────────────

# Remove a leftover stress-ng.slice cgroup (and any stale stress-ng containers
# still attached to it) from previous runs.
#
# docker never removes the parent slice created by
# `--cgroup-parent=stress-ng.slice` (smartwatts/stress-ng), so stress-ng.slice
# survives every experiment. If a later run's _freeze_cgroups then freezes it,
# every new stress-ng container is born inside a frozen cgroup (cgroup v2
# freeze propagates to newly created descendants, and fork() of a frozen
# parent cgroup starts the task with JOBCTL_TRAP_FREEZE), so stress-ng's -t
# timeout never fires and the docker run wrapper — which the scripts `wait`
# on — blocks forever. Idempotent and safe to call any time: the slice only
# ever contains stress-ng workload containers.
#
# Uses sudo -n so it never prompts for a password from an EXIT trap after the
# sudo credentials have expired; if it cannot elevate it degrades gracefully
# (the next run's cleanup, right after `sudo -v`, retries).
_cleanup_stress_cgroup() {
    local root=/sys/fs/cgroup/stress-ng.slice
    [[ -d "$root" ]] || return 0
    echo "Cleaning up leftover stress-ng cgroup ($root)..."

    # Thaw the whole tree first: a frozen leftover keeps docker run hanging
    # and blocks rmdir of its populated scopes.
    sudo -n find "$root" -name cgroup.freeze -exec sh -c 'echo 0 > "$1" 2>/dev/null || true' _ {} \; 2>/dev/null || true

    # Kill processes still attached under the slice (stale containers from an
    # aborted run — killing container PID 1 lets docker reap it via --rm and
    # systemd remove its scope). SIGKILL works on frozen tasks.
    local pid
    for pid in $(sudo -n find "$root" -name cgroup.procs -exec cat {} + 2>/dev/null | sort -u); do
        if [[ -r "/proc/$pid/cgroup" ]] && grep -q "stress-ng.slice" "/proc/$pid/cgroup" 2>/dev/null; then
            sudo -n kill -9 "$pid" 2>/dev/null || true
        fi
    done

    # Remove empty scopes, then the slice itself (bottom-up; retry while
    # docker/systemd finish reaping).
    local attempt
    for attempt in 1 2 3 4 5; do
        sudo -n find "$root" -depth -type d -exec rmdir {} + 2>/dev/null || true
        [[ ! -d "$root" ]] && break
        sleep 1
    done
    [[ -d "$root" ]] && echo "WARNING: could not remove $root (still populated?)"
}

# Wait for a backgrounded stress-ng docker-run wrapper to finish within a
# deadline. The wrapper self-terminates (-t) by design, so any wrapper still
# alive past <deadline_s> is stuck (e.g. its container was frozen at birth in
# a leftover frozen cgroup); it is killed and its container removed so the
# caller never blocks forever. Returns 0 on normal exit, 1 on forced stop.
_wait_stressor_wrapper() {
    local pid=$1 deadline_s=$2 waited=0 cid parent
    while kill -0 "$pid" 2>/dev/null; do
        (( waited += 1 ))
        if (( waited >= deadline_s )); then
            echo "WARNING: stress-ng wrapper (pid $pid) stuck after ${deadline_s}s; killing it and removing its container."
            kill -9 "$pid" 2>/dev/null || true
            for cid in $(docker ps -q 2>/dev/null || true); do
                parent=$(docker inspect --format '{{.HostConfig.CgroupParent}}' "$cid" 2>/dev/null || true)
                [[ "$parent" == "stress-ng.slice" ]] && docker rm -f "$cid" >/dev/null 2>&1 || true
            done
            wait "$pid" 2>/dev/null || true
            return 1
        fi
        sleep 1
    done
    wait "$pid" 2>/dev/null || true
    return 0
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
        # System-nested layout: experiment/<SYSTEM>/{data,results}
        local _sys_dir _sys
        for _sys_dir in "${base}/experiment"/*/; do
            [[ -d "$_sys_dir" ]] || continue
            _sys=$(basename "$_sys_dir")
            [[ "$_sys" == "archive" ]] && continue
            _archive_dir "${_sys_dir}data" "data-${_sys}"
            _archive_dir "${_sys_dir}results" "results-${_sys}"
        done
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
    _ensure_image "$image" || { echo "ERROR: image '$image' unavailable (pull failed)."; return 1; }

    mkdir -p "$output_dir"
    chmod 777 "$output_dir"
    rm -rf "$output_dir"/*

    echo "=== Formula replay (${image}) ==="

    # Bound the replay so it always ends. A complete replay takes roughly the
    # input span (the formula paces over captured samples); add a generous
    # margin so slow model-fitting never truncates valid data.
    local span_s input_end
    span_s=$(_input_span_s "$input_dir")
    input_end=$(_input_end_ms "$input_dir")
    echo "  Input span: ${span_s}s"

    _infer_containers_start "$input_dir" "$output_dir" "$config_file" "$image" || {
        _cleanup_infer
        return 1
    }
    local rc=0
    _infer_wait "$output_dir" "$input_end" "$span_s" "$(_image_tag "$image")" || rc=1
    _cleanup_infer

    # Completion check: the newest inferred report should cover (at least
    # approximately) the newest captured sensor sample.
    local newest_report newest_output
    newest_report=$(find "$output_dir" -name PowerReport.csv -type f 2>/dev/null \
        -exec awk -F, 'NR>1 {last=$1} END {print last+0, FILENAME}' {} + \
        | sort -n | tail -1)
    newest_output=$(echo "$newest_report" | awk '{print $1}')
    if [[ -n "$newest_output" && -n "$input_end" && "$newest_output" -lt "$input_end" ]]; then
        echo "WARNING: inferred data is incomplete: newest report ts $newest_output ms < newest input ts $input_end ms."
    fi

    echo "  Replay done → $output_dir"
    return $rc
}

# ─── Offline inference (multi-image formula replay) ───────────────────────────

# Derive a filesystem-safe tag from an image reference: the last segment after
# splitting on both '/' and ':'. E.g.:
#   vmerv/smartwatts:xgboost       -> xgboost
#   powerapi/smartwatts-formula    -> smartwatts-formula
#   powerapi/smartwatts-formula:latest -> latest
_image_tag() {
    local image=$1
    echo "${image##*[/:]}"
}

# Newest input timestamp (ms) across the sensor CSVs in <dir>.
_input_end_ms() {
    local dir=$1 csv last
    local end=0
    for csv in rapl.csv msr.csv core.csv; do
        [[ -f "$dir/$csv" ]] || continue
        last=$(awk -F, 'NR>1 {last=$1} END {print last+0}' "$dir/$csv")
        [[ -n "$last" && "$last" -gt "$end" ]] && end=$last
    done
    echo "$end"
}

# Oldest input timestamp (ms) across the sensor CSVs in <dir> (0 if empty).
_input_start_ms() {
    local dir=$1 csv first
    local start=0
    for csv in rapl.csv msr.csv core.csv; do
        [[ -f "$dir/$csv" ]] || continue
        first=$(awk -F, 'NR>1 && $1+0>0 {print $1; exit}' "$dir/$csv")
        [[ -n "$first" && ( "$start" -eq 0 || "$first" -lt "$start" ) ]] && start=$first
    done
    echo "$start"
}

# Input span in seconds (fallback 3600 when it cannot be determined).
_input_span_s() {
    local dir=$1 start end
    start=$(_input_start_ms "$dir")
    end=$(_input_end_ms "$dir")
    local span=$(( (end - start) / 1000 ))
    [[ "$span" -gt 0 ]] || span=3600
    echo "$span"
}

# Newest sensor-rapl PowerReport timestamp (ms) in <out-dir> (0 if none yet).
_newest_rapl_report_ms() {
    local out=$1 report
    report="$out/sensor-rapl/PowerReport.csv"
    [[ -f "$report" ]] || { echo 0; return; }
    awk -F, 'NR>1 {last=$1} END {print last+0}' "$report"
}

INFER_POLL="${INFER_POLL:-120}"
INFER_STALL_POLLS=3
INFER_TOLERANCE_MS=5000
# Safety-net wall-clock bound for a replay. The formula is CPU-bound (no
# real-time pacing) and the xgboost model can run ~10-20x slower than the input
# span during warmup, so the timeout is intentionally generous: it only exists
# to catch containers that never finish, while the input-end and stall checks
# do the real completion detection.
INFER_TIMEOUT_FACTOR="${INFER_TIMEOUT_FACTOR:-8}"
INFER_TIMEOUT_FLOOR="${INFER_TIMEOUT_FLOOR:-3600}"
# Maximum number of inference containers to run in parallel.  Batching avoids
# OOM-killing when many formula variants are active at once.  Override via
# INFER_BATCH_SIZE env var (0 = unlimited, run all at once).
INFER_BATCH_SIZE="${INFER_BATCH_SIZE:-3}"
INFER_CONTAINERS=()

# Start a detached formula replay container (CSV puller, offline replay).
#   _infer_containers_start <input-dir> <output-dir> <config-file> <image>
# Registers the container name in INFER_CONTAINERS so _cleanup_infer can stop
# and remove it (including on Ctrl-C via the caller's trap).
_infer_containers_start() {
    local input_dir=$1 output_dir=$2 config_file=$3 image=$4
    local tag
    tag=$(_image_tag "$image")
    [[ -f "$config_file" ]] || { echo "ERROR: formula config not found: $config_file"; return 1; }
    # Docker bind mounts require absolute host paths.
    [[ "$input_dir" == /* ]] || input_dir="$(cd "$input_dir" && pwd)"
    [[ "$output_dir" == /* ]] || output_dir="$(cd "$output_dir" && pwd)"
    [[ "$config_file" == /* ]] || config_file="$(cd "$(dirname "$config_file")" && pwd)/$(basename "$config_file")"
    mkdir -p "$output_dir"
    chmod 777 "$output_dir"
    echo "  Starting infer container $(_infer_container_name "$tag") (${image})..."
    docker rm -f "$(_infer_container_name "$tag")" 2>/dev/null || true
    docker run -d --name "$(_infer_container_name "$tag")" --network host \
        -v "$config_file:/config_smartwatts_csv.json:ro" \
        -v "$input_dir:/data/input:ro" \
        -v "$output_dir:/data/output" \
        "$image" --config-file /config_smartwatts_csv.json || {
        echo "ERROR: failed to start infer container for '$image'."
        return 1
    }
    INFER_CONTAINERS+=("$tag")
}

_cleanup_infer() {
    local tag
    for tag in "${INFER_CONTAINERS[@]:-}"; do
        echo "  Stopping/removing infer container $(_infer_container_name "$tag")..."
        docker stop -t 10 "$(_infer_container_name "$tag")" 2>/dev/null || true
        docker rm -f "$(_infer_container_name "$tag")" 2>/dev/null || true
    done
    INFER_CONTAINERS=()
}

# Container-name prefix for formula replay containers. Scenario scripts set
# this to a unique value (e.g. their SCENARIO_DIR basename) so parallel runs
# from different scenarios never collide on container names.
INFER_CONTAINER_PREFIX="${INFER_CONTAINER_PREFIX:-sw-infer}"

_infer_container_name() {
    echo "${INFER_CONTAINER_PREFIX}-$1"
}

# Poll a running replay until it reaches the input end, or the container exits
# early, or no progress is made for 3 consecutive polls, or a hard wall-clock
# timeout is hit. Returns 0 only when the input end was reached (within a
# trailing grace window — the formula naturally stops a few seconds before the
# very last input tick).
#   _infer_wait <out-dir> <input-end-ms> <span-s> <tag>
_infer_wait() {
    local out_dir=$1 input_end=$2 span_s=$3 tag=$4
    local timeout_s hard_deadline stall last_newest seen=0 newest state
    timeout_s=$(( span_s * INFER_TIMEOUT_FACTOR + 600 ))
    (( timeout_s < INFER_TIMEOUT_FLOOR )) && timeout_s=$INFER_TIMEOUT_FLOOR
    hard_deadline=$(( SECONDS + timeout_s ))
    local grace_ms=$(( span_s * 2 / 100 * 1000 ))
    (( grace_ms < INFER_TOLERANCE_MS )) && grace_ms=$INFER_TOLERANCE_MS
    (( grace_ms > 120000 )) && grace_ms=120000
    stall=0
    last_newest=0
    echo "  [$tag] Waiting for replay (poll ${INFER_POLL}s, hard timeout ${timeout_s}s)..."
    while :; do
        newest=$(_newest_rapl_report_ms "$out_dir")
        state=$(docker inspect -f '{{.State.Status}}' "$(_infer_container_name "$tag")" 2>/dev/null || true)
        [[ -n "$state" ]] && seen=1

        if (( newest >= input_end - grace_ms )); then
            echo "  [$tag] complete: newest report ${newest} ms within ${grace_ms} ms of input end ${input_end} ms."
            return 0
        fi
        if (( seen )) && [[ "$state" != "running" ]]; then
            echo "WARNING: [$tag] formula container exited before reaching the input end"
            echo "         (newest report ${newest} ms < input end ${input_end} ms). Output may be incomplete."
            return 1
        fi
        if (( newest <= last_newest )); then
            (( stall++ )) || true
            if (( stall >= INFER_STALL_POLLS )); then
                echo "WARNING: [$tag] no new rapl output for $(( INFER_STALL_POLLS * INFER_POLL ))s"
                echo "         (newest ${newest} ms < input end ${input_end} ms). Stopping."
                return 1
            fi
        else
            stall=0
        fi
        last_newest=$newest
        if (( SECONDS >= hard_deadline )); then
            echo "WARNING: [$tag] hard replay timeout ${timeout_s}s reached"
            echo "         (newest ${newest} ms < input end ${input_end} ms)."
            return 1
        fi
        sleep "$INFER_POLL"
    done
}

# Copy run metadata from the captured data dir into an inference output dir so
# `result` is self-contained on a single folder.
_copy_metadata() {
    local input_dir=$1 out_dir=$2 meta
    for meta in timestamps.csv manifest.csv phases.csv plan.json run_metadata.env config_smartwatts_csv.json; do
        [[ -f "$input_dir/$meta" ]] && cp "$input_dir/$meta" "$out_dir/$meta" 2>/dev/null || true
    done
}

_ensure_image() {
    local image=$1
    if docker image inspect "$image" >/dev/null 2>&1; then
        return 0
    fi
    echo "  Image '$image' not present locally, pulling..."
    docker pull "$image"
}

# Map an image tag to the basename of its shared formula config ("" = base
# config). Several image tags share one config because they differ only by the
# same app-parameter change.
_config_config_basename() {
    case "$1" in
        idle|per_cpu_inference) echo "new" ;;
        xgboost) echo "xgboost" ;;
        *) echo "" ;;
    esac
}

# Resolve the formula config file for a specific image tag from <dir>. The most
# specific match wins (based on the tag's config basename; "" skips to host):
#   <dir>/config_smartwatts_csv_<basename>_<system>.json
#   <dir>/config_smartwatts_csv_<basename>.json
#   <dir>/config_smartwatts_csv_<system>.json
#   <dir>/config_smartwatts_csv.json
_config_for_tag() {
    local dir=$1 tag=$2
    local sys="${TARGET_SYSTEM:-${SYSTEM:-}}"
    local base
    base=$(_config_config_basename "$tag")
    local cfg
    for cfg in \
        "$dir/config_smartwatts_csv_${base}_${sys}.json" \
        "$dir/config_smartwatts_csv_${base}.json" \
        "$dir/config_smartwatts_csv_${sys}.json" \
        "$dir/config_smartwatts_csv.json"; do
        [[ -f "$cfg" ]] && { echo "$cfg"; return 0; }
    done
    return 1
}

# Run the formula for several images in parallel against one sensor-CSV dir.
#   _infer_many <input-dir> <out-base-dir> <config-dir> <images...>
# Each image's PowerReports go to <out-base-dir>/<tag>/, using the per-tag
# formula config resolved from <config-dir> via _config_for_tag (recorded as
# config_smartwatts_csv.json inside the tag dir). Fails (before starting
# anything) on duplicate tags, on a tag dir that already holds inference
# output, or when no config exists for a tag. Images that cannot be obtained
# (missing locally and pull fails) are skipped with a warning; if none could be
# started the whole run fails. Containers are started in batches of
# INFER_BATCH_SIZE (default 4, 0 = unlimited) to avoid OOM kills.
_infer_many() {
    local input_dir=$1 out_base=$2 config_dir=$3
    shift 3
    local images=("$@")
    local tags=() pending=() tag t out_dir input_end span_s config_file
    for img in "${images[@]}"; do
        tag=$(_image_tag "$img")
        for t in "${tags[@]:-}"; do
            [[ "$t" == "$tag" ]] && {
                echo "ERROR: images map to duplicate tag '$tag' ('$t' vs '$img')."
                return 1
            }
        done
        tags+=("$tag")
    done
    [[ -d "$input_dir" ]] || { echo "ERROR: input dir not found: $input_dir"; return 1; }
    input_end=$(_input_end_ms "$input_dir")
    [[ "$input_end" -gt 0 ]] || { echo "ERROR: no sensor timestamps found in $input_dir"; return 1; }
    span_s=$(_input_span_s "$input_dir")

    echo "=== Formula inference (${#images[@]} image(s), input span ~${span_s}s) ==="

    # Pre-check: skip images with existing output, pull missing images, resolve configs.
    for img in "${images[@]}"; do
        tag=$(_image_tag "$img")
        out_dir="$out_base/$tag"
        if [[ -d "$out_dir" ]] && [[ -n "$(find "$out_dir" -name PowerReport.csv -type f -print -quit 2>/dev/null)" ]]; then
            echo "WARNING: tag dir already has inference output: $out_dir — skipping."
            continue
        fi
        _ensure_image "$img" || {
            echo "WARNING: image '$img' unavailable (pull failed); skipping."
            continue
        }
        _config_for_tag "$config_dir" "$tag" >/dev/null || {
            echo "ERROR: no formula config for tag '$tag' in $config_dir."
            return 1
        }
        pending+=("$img")
    done

    if [[ ${#pending[@]} -eq 0 ]]; then
        echo "ERROR: no image could be started; nothing to infer."
        return 1
    fi

    local batch_size=$INFER_BATCH_SIZE
    local total=${#pending[@]}
    local rc=0 idx=0

    if (( batch_size <= 0 )); then
        batch_size=$total
    fi
    echo "  Running in batches of $batch_size ($total image(s) to infer)..."

    while (( idx < total )); do
        local -a batch=()
        local batch_end=$(( idx + batch_size ))
        (( batch_end > total )) && batch_end=$total
        for (( i=idx; i<batch_end; i++ )); do
            batch+=("${pending[$i]}")
        done
        local batch_num=$(( idx / batch_size + 1 ))
        local batch_total=$(( (total + batch_size - 1) / batch_size ))
        echo "  --- Batch $batch_num/$batch_total (${#batch[@]} container(s)) ---"

        local started=()
        for img in "${batch[@]}"; do
            tag=$(_image_tag "$img")
            out_dir="$out_base/$tag"
            config_file=$(_config_for_tag "$config_dir" "$tag")
            _infer_containers_start "$input_dir" "$out_dir" "$config_file" "$img" || {
                _cleanup_infer
                return 1
            }
            started+=("$tag")
        done

        for tag in "${started[@]}"; do
            _infer_wait "$out_base/$tag" "$input_end" "$span_s" "$tag" || rc=1
            _copy_metadata "$out_base" "$out_base/$tag"
            config_file=$(_config_for_tag "$config_dir" "$tag") || continue
            cp "$config_file" "$out_base/$tag/config_smartwatts_csv.json"
        done
        _cleanup_infer
        INFER_CONTAINERS=()

        idx=$batch_end
    done
    return $rc
}

# Compute per-tag results for several images. <out-base>/<tag> holds the
# inference output; <res-base>/<tag> the curated results. Tags with no
# inference output are skipped with a warning (rc=1); tags whose results dir
# already exists are also skipped with a warning.
# Delegates per-scenario work to the _scenario_result hook:
#   _scenario_result <tag> <out-dir> <results-dir>
_result_many() {
    local out_base=$1 res_base=$2
    shift 2
    local images=("$@")
    local tag out_dir res_dir rc=0
    for img in "${images[@]}"; do
        tag=$(_image_tag "$img")
        out_dir="$out_base/$tag"
        res_dir="$res_base/$tag"
        if [[ ! -d "$out_dir" ]]; then
            echo "WARNING: no inference output for tag '$tag' at $out_dir — skipping."
            echo "  Run infer first: $0 infer [images...]"
            rc=1
            continue
        fi
        if [[ -d "$res_dir" ]] && [[ -n "$(ls -A "$res_dir" 2>/dev/null)" ]]; then
            echo "WARNING: results dir already exists for tag '$tag' — skipping: $res_dir"
            continue
        fi
        echo "=== Results for tag '$tag' ==="
        _scenario_result "$tag" "$out_dir" "$res_dir" || rc=1
    done
    return $rc
}

# Like _result_many, but auto-runs inference for any image tag that lacks
# formula output before computing its results:
#   _result_many_auto <input-dir> <out-base> <res-base> <config-dir> <images...>
# <input-dir> is the captured sensor-CSV dir, <config-dir> the scenario dir used
# to resolve each tag's formula config (see _config_for_tag). Tags with no
# PowerReport.csv in <out-base>/<tag> are inferred first via _infer_many.
_result_many_auto() {
    local input_dir=$1 out_base=$2 res_base=$3 config_dir=$4
    shift 4
    local images=("$@")
    local missing=() tag img
    for img in "${images[@]}"; do
        tag=$(_image_tag "$img")
        if [[ ! -d "$out_base/$tag" ]] || \
           [[ -z "$(find "$out_base/$tag" -name PowerReport.csv -type f -print -quit 2>/dev/null)" ]]; then
            missing+=("$img")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Inference output missing for: ${missing[*]} — running infer first."
        _infer_many "$input_dir" "$out_base" "$config_dir" "${missing[@]}" || return 1
    fi
    _result_many "$out_base" "$res_base" "${images[@]}"
}

# Like _result_many_auto, but tolerant of results that already exist (never
# fails with "results dir already exists"): auto-infers any image missing
# formula output, then computes results only for tags whose results dir is
# missing/empty. Used by the validation `summary` command so it is safe to run
# after `result`/`process`. The caller builds the summary table itself.
#   _summary_many <input-dir> <out-base> <res-base> <config-dir> <images...>
_summary_many() {
    local input_dir=$1 out_base=$2 res_base=$3 config_dir=$4
    shift 4
    local images=("$@")
    local missing=() missing_res=() tag img out_dir res_dir rc=0
    for img in "${images[@]}"; do
        tag=$(_image_tag "$img")
        out_dir="$out_base/$tag"
        if [[ ! -d "$out_dir" ]] || \
           [[ -z "$(find "$out_dir" -name PowerReport.csv -type f -print -quit 2>/dev/null)" ]]; then
            missing+=("$img")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Inference output missing for: ${missing[*]} — running infer first."
        _infer_many "$input_dir" "$out_base" "$config_dir" "${missing[@]}" || rc=1
    fi
    for img in "${images[@]}"; do
        tag=$(_image_tag "$img")
        res_dir="$res_base/$tag"
        if [[ ! -d "$res_dir" ]] || [[ -z "$(ls -A "$res_dir" 2>/dev/null)" ]]; then
            missing_res+=("$img")
        fi
    done
    if [[ ${#missing_res[@]} -gt 0 ]]; then
        echo "Results missing for: ${missing_res[*]} — computing them now."
        _result_many "$out_base" "$res_base" "${missing_res[@]}" || rc=1
    fi
    return $rc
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
