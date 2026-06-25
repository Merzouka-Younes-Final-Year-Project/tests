#!/bin/bash

# ─────────────────────────────────────────────────────────────────────────────
# test.sh — DVFS frequency migration test
#
# Usage:
#   ./test.sh [N]    Run N experiments (default: 1)
#
# Measures power as frequency is transferred from an idle core to a workload
# core in DVFS_STEPS steps. At each step, WORKLOAD_CPU and IDLE_CPU move by
# the same interval in opposite directions (mirror walk).
#
# Configuration (set in ../.env):
#   WORKLOAD_CPU      — core running the stressor
#   IDLE_CPU          — mirror core (falls back to TARGET_CPU, then first of IDLE_CPUS)
#   IRQ_CPU           — core to receive all pinned IRQs
#   DVFS_STEPS        — number of frequency steps (default: 4, must be >= 2)
#   DVFS_STEP_DURATION— seconds per step (default: 30)
#   DVFS_PRE_STRESS   — idle window before/after stressor (default: 30)
#
# Per-experiment timeline:
#   PRE_STRESS idle → stressor starts → step 1 → step 2 → ... → stressor ends → PRE_STRESS idle
#
# ─────────────────────────────────────────────────────────────────────────────

# ── Defaults (overridden by ../.env) ─────────────────────────────────────────
DVFS_STEPS=4
DVFS_STEP_DURATION=30
DVFS_PRE_STRESS=30
DVFS_TAG=v_test

# ── Reserved bin/ names that must never be overwritten ─────────────────────────
RESERVED_BIN_NAMES=(scaphandre scaphandre.bak v1 v2)

NOISY_SERVICES=(
    irqbalance thermald cron anacron bluetooth NetworkManager
    wpa_supplicant systemd-timesyncd avahi-daemon cups cups-browsed
    ModemManager snapd packagekit systemd-resolved upower
)

# ─── Load environment ─────────────────────────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/../.env"
    [[ -f "$env_file" ]] || {
        echo "ERROR: ../.env not found."
        echo "  Copy ../.env.example to ../.env and configure for this system."
        exit 1
    }
    # shellcheck source=/dev/null
    source "$env_file"

    # Load local dvfs/.env (overrides ../.env)
    local local_env="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$local_env" ]] && source "$local_env"

    for var in WORKLOAD_CPU IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in ../.env"; exit 1; }
    done
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be an integer"; exit 1; }
    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]       || { echo "ERROR: IRQ_CPU must be an integer"; exit 1; }

    # ── Resolve IDLE_CPU ─────────────────────────────────────────────────────
    if [[ -z "${IDLE_CPU:-}" ]]; then
        if [[ -n "${TARGET_CPU:-}" ]]; then
            IDLE_CPU="$TARGET_CPU"
            echo "  NOTE: IDLE_CPU not set, using TARGET_CPU=${TARGET_CPU}"
        elif [[ -n "${IDLE_CPUS:-}" ]]; then
            IDLE_CPU="${IDLE_CPUS%%[,\-]*}"
            echo "  NOTE: IDLE_CPU not set, using first of IDLE_CPUS: ${IDLE_CPU}"
        else
            echo "ERROR: IDLE_CPU is not set and neither TARGET_CPU nor IDLE_CPUS are available."
            echo "  Set IDLE_CPU in ../.env to a single idle core to use as the DVFS mirror."
            exit 1
        fi
    fi
    [[ "$IDLE_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: IDLE_CPU must be a single integer"; exit 1; }

    [[ "$WORKLOAD_CPU" != "$IDLE_CPU" ]] || {
        echo "ERROR: WORKLOAD_CPU and IDLE_CPU cannot be the same core (both=${WORKLOAD_CPU})."
        exit 1
    }
    [[ "$IRQ_CPU" != "$WORKLOAD_CPU" && "$IRQ_CPU" != "$IDLE_CPU" ]] || {
        echo "ERROR: IRQ_CPU (${IRQ_CPU}) must differ from both WORKLOAD_CPU (${WORKLOAD_CPU}) and IDLE_CPU (${IDLE_CPU})."
        exit 1
    }

    # ── Validate timing ───────────────────────────────────────────────────────
    [[ "$DVFS_STEPS" =~ ^[0-9]+$ ]] && (( DVFS_STEPS >= 2 )) || {
        echo "ERROR: DVFS_STEPS must be an integer >= 2 (got '${DVFS_STEPS}')"; exit 1
    }

    # ── Discover available frequencies for WORKLOAD_CPU ───────────────────────
    local freq_file="/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/scaling_available_frequencies"
    AVAIL_FREQS_KHZ=()
    if [[ -r "$freq_file" ]]; then
        mapfile -t AVAIL_FREQS_KHZ < <(tr ' ' '\n' < "$freq_file" | grep -E '^[0-9]+$' | sort -n)
    fi
    local n_avail=${#AVAIL_FREQS_KHZ[@]}
    if (( n_avail < 2 )); then
        local driver
        driver=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/scaling_driver" 2>/dev/null || echo "unknown")
        echo "ERROR: cpu${WORKLOAD_CPU} exposes fewer than 2 available frequencies (current driver: ${driver})."
        echo ""
        echo "  The DVFS test requires the acpi-cpufreq driver with per-core frequency control."
        echo "  The 'userspace' governor then sets individual core frequencies via"
        echo "  scaling_setspeed using the frequencies listed in scaling_available_frequencies."
        echo ""
        if [[ "$driver" == "intel_pstate" ]]; then
            echo "  Your system uses intel_pstate, which hides scaling_available_frequencies."
            echo "  To switch to acpi-cpufreq, add the following to your kernel cmdline:"
            echo ""
            echo "    intel_pstate=disable"
            echo ""
            echo "  In /etc/default/grub, add it to GRUB_CMDLINE_LINUX, for example:"
            echo '    GRUB_CMDLINE_LINUX="intel_pstate=disable isolcpus='${WORKLOAD_CPU}' nohz_full='${WORKLOAD_CPU}' rcu_nocbs='${WORKLOAD_CPU}'"'
            echo ""
            echo "  Then regenerate your bootloader config and reboot:"
            echo "    sudo grub2-mkconfig -o /boot/grub2/grub.cfg   (RHEL/Fedora)"
            echo "    sudo update-grub                                 (Debian/Ubuntu)"
            echo ""
            echo "  After reboot, scaling_driver should report 'acpi-cpufreq' and this check"
            echo "  will pass."
        else
            echo "  Unrecognised or unsupported scaling driver '${driver}'."
            echo "  Only acpi-cpufreq with userspace governor is currently supported."
        fi
        exit 1
    fi

    # ── Check STEPS <= available freqs ───────────────────────────────────────
    if (( DVFS_STEPS > n_avail )); then
        echo "WARNING: DVFS_STEPS=${DVFS_STEPS} exceeds the number of available frequencies (${n_avail})."
        echo "  Clamping DVFS_STEPS to ${n_avail}."
        DVFS_STEPS=$n_avail
    fi

    # ── Compute evenly-spaced step indices into AVAIL_FREQS_KHZ ─────────────
    STEP_FREQS_KHZ=()
    for (( i=0; i<DVFS_STEPS; i++ )); do
        local idx=$(( (i * (n_avail - 1)) / (DVFS_STEPS - 1) ))
        STEP_FREQS_KHZ+=("${AVAIL_FREQS_KHZ[$idx]}")
    done

    # ── Verify userspace governor is available ────────────────────────────────
    local gov_file="/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/scaling_available_governors"
    grep -qw userspace "$gov_file" 2>/dev/null || {
        echo "ERROR: 'userspace' governor not available for cpu${WORKLOAD_CPU}."
        echo "  Available governors: $(cat "$gov_file" 2>/dev/null || echo 'unknown')"
        echo "  The DVFS test requires per-core frequency control via the userspace governor."
        exit 1
    }

    # ── IRQ affinity masks ────────────────────────────────────────────────────
    IRQ_AFFINITY_MASK=$(printf '%x' $(( 1 << IRQ_CPU )))
    ALL_CPU_MASK=$(printf '%x' $(( (1 << $(nproc --all)) - 1 )))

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

# ─── Prerequisites ────────────────────────────────────────────────────────────

_check_prerequisites() {
    local isolated nohz
    isolated=$(cat /sys/devices/system/cpu/isolated 2>/dev/null | tr -d '\n')
    nohz=$(cat /sys/devices/system/cpu/nohz_full 2>/dev/null | tr -d '\n')

    if [[ -z "$isolated" ]] || [[ -z "$nohz" ]]; then
        echo "WARNING: isolcpus/nohz_full not configured for cpu${WORKLOAD_CPU}."
        echo "  For cleanest results, add to GRUB_CMDLINE_LINUX in /etc/default/grub:"
        echo "    isolcpus=${WORKLOAD_CPU} nohz_full=${WORKLOAD_CPU} rcu_nocbs=${WORKLOAD_CPU}"
        echo "  Then: sudo grub2-mkconfig -o /boot/grub2/grub.cfg && reboot"
        echo "  Continuing anyway — results may include OS scheduler noise on cpu${WORKLOAD_CPU}."
    fi

    [[ -f "../stress-ng" ]]     || { echo "ERROR: stress-ng not found at ../stress-ng."; exit 1; }
}

# ─── Tag compilation ──────────────────────────────────────────────────────────

_is_reserved() {
    local name=$1
    for r in "${RESERVED_BIN_NAMES[@]}"; do
        [[ "$name" == "$r" ]] && return 0
    done
    return 1
}

_ensure_binaries() {
    mkdir -p ./bin

    local scaphandre_dir="${BASH_SOURCE[0]%/*}/../../scaphandre"

    # Tag-specific compilation
    if [[ -n "${DVFS_TAG:-}" ]]; then
        if [[ -f "./bin/$DVFS_TAG" ]]; then
            echo "  Using existing bin/$DVFS_TAG for tag '$DVFS_TAG'"
            cp "./bin/$DVFS_TAG" ./bin/scaphandre
            chmod +x ./bin/scaphandre
            return 0
        fi

        echo "=== Compiling tag '$DVFS_TAG' ==="
        [[ -d "$scaphandre_dir" ]] || { echo "ERROR: scaphandre repo not found at $scaphandre_dir"; exit 1; }
        _is_reserved "$DVFS_TAG" && { echo "ERROR: tag '$DVFS_TAG' clashes with a reserved bin/ name."; exit 1; }

        local orig_branch orig_commit
        orig_commit=$(git -C "$scaphandre_dir" rev-parse HEAD 2>/dev/null) || { echo "ERROR: not a git repo: $scaphandre_dir"; exit 1; }
        orig_branch=$(git -C "$scaphandre_dir" symbolic-ref --short HEAD 2>/dev/null || echo "")

        _restore_scaphandre_repo() {
            if [[ -n "$orig_branch" ]]; then
                git -C "$scaphandre_dir" checkout "$orig_branch" 2>/dev/null || true
            else
                git -C "$scaphandre_dir" checkout "$orig_commit" 2>/dev/null || true
            fi
        }
        trap _restore_scaphandre_repo EXIT

        git -C "$scaphandre_dir" checkout "$DVFS_TAG"
        if ! cargo build --release --manifest-path "$scaphandre_dir/Cargo.toml"; then
            echo "ERROR: cargo build failed for tag $DVFS_TAG"
            exit 1
        fi
        cp "$scaphandre_dir/target/release/scaphandre" "./bin/$DVFS_TAG"
        chmod +x "./bin/$DVFS_TAG"

        trap - EXIT
        _restore_scaphandre_repo

        cp "./bin/$DVFS_TAG" ./bin/scaphandre
        chmod +x ./bin/scaphandre
        echo "  → bin/$DVFS_TAG → bin/scaphandre"
        return 0
    fi

    # No tag: ensure bin/scaphandre exists
    [[ -f "./bin/scaphandre" ]] && return 0

    echo "=== No binary found — compiling from HEAD ==="
    [[ -d "$scaphandre_dir" ]] || { echo "ERROR: scaphandre repo not found at $scaphandre_dir"; exit 1; }
    if ! cargo build --release --manifest-path "$scaphandre_dir/Cargo.toml"; then
        echo "ERROR: cargo build failed"
        exit 1
    fi
    cp "$scaphandre_dir/target/release/scaphandre" ./bin/scaphandre
    chmod +x ./bin/scaphandre
    echo "  → bin/scaphandre (HEAD)"
}

# ─── Noise reduction / restore ───────────────────────────────────────────────

_set_core_freq_khz() {
    local cpu=$1 freq_khz=$2
    echo userspace | sudo tee "/sys/devices/system/cpu/cpu${cpu}/cpufreq/scaling_governor" >/dev/null
    echo "$freq_khz" | sudo tee "/sys/devices/system/cpu/cpu${cpu}/cpufreq/scaling_setspeed" >/dev/null
}

_reduce_noise() {
    echo "=== Reducing system noise ==="

    for svc in "${NOISY_SERVICES[@]}"; do
        sudo systemctl stop "$svc" 2>/dev/null || true
    done

    echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
    echo 0 | sudo tee /proc/sys/kernel/randomize_va_space >/dev/null
    sudo swapoff -a 2>/dev/null && echo "  Swap disabled." || echo "  WARNING: swapoff failed (may not have swap)."

    # Set all cores to performance governor (baseline); WORKLOAD/IDLE switched to userspace later
    echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor >/dev/null
    echo 1 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true

    # Brightness ~10% to reduce backlight/GPU power noise
    if command -v brightnessctl &>/dev/null; then
        brightnessctl set "10%" 2>/dev/null || true
        pkill -SIGRTMIN+1 i3blocks 2>/dev/null || true
    fi

    # Pin all IRQs to IRQ_CPU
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

    echo "System tuned. Settling 10s..."
    sleep 10
}

_restore_noise() {
    echo "=== Restoring system ==="

    echo 2 | sudo tee /proc/sys/kernel/randomize_va_space >/dev/null
    echo 0 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true
    sudo swapon -a 2>/dev/null || true

    # Restore governors on both cores
    echo performance | sudo tee "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/scaling_governor" >/dev/null 2>/dev/null || true
    echo performance | sudo tee "/sys/devices/system/cpu/cpu${IDLE_CPU}/cpufreq/scaling_governor" >/dev/null 2>/dev/null || true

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

    # Restore IRQ affinity
    for f in /proc/irq/*/smp_affinity; do
        echo "$ALL_CPU_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done

    for svc in "${NOISY_SERVICES[@]}"; do
        sudo systemctl start "$svc" 2>/dev/null || true
    done

    echo "Restored. Consider rebooting for full cleanliness."
}

# ─── C-state helpers ─────────────────────────────────────────────────────────

_enable_all_cstates() {
    cpupower idle-set --enable-all 2>/dev/null || true
}

# ─── Experiment ───────────────────────────────────────────────────────────────

_run_experiment() {
    local experiment_index=$1
    local stress_duration=$(( DVFS_STEPS * DVFS_STEP_DURATION ))

    echo "=== Experiment ${experiment_index} ==="

    # Enable C-states on all cores
    _enable_all_cstates

    # Pre-stress idle baseline
    echo "  [1/3] Pre-stress idle (${DVFS_PRE_STRESS}s)..."
    local TS_START
    TS_START=$(date +%s)
    sleep "${DVFS_PRE_STRESS}"

    # Set initial frequencies: workload=min, idle=max
    _set_core_freq_khz "$WORKLOAD_CPU" "${STEP_FREQS_KHZ[0]}"
    _set_core_freq_khz "$IDLE_CPU"     "${STEP_FREQS_KHZ[$(( DVFS_STEPS - 1 ))]}"

    # Start stressor
    echo "  [2/3] Starting stressor on cpu${WORKLOAD_CPU}, running ${DVFS_STEPS} steps x ${DVFS_STEP_DURATION}s..."
    local TS_STRESSOR
    TS_STRESSOR=$(date +%s)
    taskset -c "${WORKLOAD_CPU}" \
        ../stress-ng -c 1 -t "${stress_duration}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid=$!

    # Walk through frequency steps
    printf 'experiment,step,ts,workload_cpu,idle_cpu,workload_freq_khz,idle_freq_khz\n' \
        >> ./data/dvfs_steps.csv 2>/dev/null || true
    for (( s=0; s<DVFS_STEPS; s++ )); do
        local w_freq="${STEP_FREQS_KHZ[$s]}"
        local i_freq="${STEP_FREQS_KHZ[$(( DVFS_STEPS - 1 - s ))]}"
        _set_core_freq_khz "$WORKLOAD_CPU" "$w_freq"
        _set_core_freq_khz "$IDLE_CPU"     "$i_freq"
        local TS_STEP
        TS_STEP=$(date +%s)
        echo "    Step $(( s + 1 ))/${DVFS_STEPS}: cpu${WORKLOAD_CPU}=$(( w_freq / 1000 ))MHz  cpu${IDLE_CPU}=$(( i_freq / 1000 ))MHz"
        printf '%s,%s,%s,%s,%s,%s,%s\n' \
            "$experiment_index" "$(( s + 1 ))" "$TS_STEP" \
            "$WORKLOAD_CPU" "$IDLE_CPU" "$w_freq" "$i_freq" \
            >> ./data/dvfs_steps.csv
        sleep "${DVFS_STEP_DURATION}"
    done

    # Wait for stressor to finish (it times out naturally)
    wait "$stress_pid" 2>/dev/null || true
    local TS_STOPPED
    TS_STOPPED=$(date +%s)

    # Post-stress idle observation
    echo "  [3/3] Post-stress idle (${DVFS_PRE_STRESS}s)..."
    sleep "${DVFS_PRE_STRESS}"
    local TS_POST
    TS_POST=$(date +%s)

    printf '%s,%s,%s,%s,%s\n' \
        "$experiment_index" "$TS_START" "$TS_STRESSOR" "$TS_STOPPED" "$TS_POST" \
        >> ./data/timestamps.csv

    echo "  Experiment ${experiment_index} done."
}

# ─── Extraction ────────────────────────────────────────────────────────────────

_get_max_experiment_number() {
    local folder=$1 max_num=0
    if [[ -d "$folder" ]]; then
        while IFS= read -r file; do
            num=$(basename "$file" .json)
            [[ "$num" =~ ^[0-9]+$ ]] && (( num > max_num )) && max_num=$num
        done < <(find "$folder" -maxdepth 1 -name "*.json" -type f 2>/dev/null)
    fi
    echo $max_num
}

_extract_experiment_data() {
    local start_ts=$1 end_ts=$2 exp_num=$3

    # Socket
    echo "[$(grep -aE '{.+' ./data/energy.json | jq --arg s "$start_ts" --arg e "$end_ts" \
        'select(.sockets[0].timestamp >= ($s | tonumber) and .sockets[0].timestamp < ($e | tonumber)) |
         (.sockets[0].domains // [] | map(select(.name == "core")) | first) as $cd |
         {id: .sockets[0].id, consumption: .sockets[0].consumption, timestamp: .sockets[0].timestamp,
          idle: (.idle // 0), activation: (.sockets[0].activation // null),
          background: (.sockets[0].background // 0), core_domain: $cd,
          core_domain_consumption: ($cd.consumption // null),
          core_domain_background: ($cd.background // null)}' | sed '$!s/}$/},/g' 2>/dev/null)]" \
        > "./data/socket/$exp_num.json"

    # Consumer (stress-ng)
    echo "[$(grep -aE '{.+' ./data/energy.json | jq --arg s "$start_ts" --arg e "$end_ts" \
        'select(.consumers) | .consumers[] |
         select((.exe | test("stress-ng")) and .timestamp >= ($s | tonumber) and .timestamp < ($e | tonumber)) |
         {exe: .exe, pid: .pid, consumption: .consumption, timestamp: .timestamp}' \
        | sed '$!s/}$/},/g' 2>/dev/null)]" \
        > "./data/consumer/$exp_num.json"

    # Host
    echo "[$(grep -aE '{.+' ./data/energy.json | jq --arg s "$start_ts" --arg e "$end_ts" \
        'select(.host.timestamp >= ($s | tonumber) and .host.timestamp < ($e | tonumber)) |
         {consumption: .host.consumption, timestamp: .host.timestamp, idle: (.idle // 0),
          activation: (.host.activation // 0), background: (.host.background // 0)}' \
        | sed '$!s/}$/},/g' 2>/dev/null)]" \
        > "./data/host/$exp_num.json"

    # Overhead (scaphandre self-consumption)
    echo "[$(grep -aE '{.+' ./data/energy.json | jq --arg s "$start_ts" --arg e "$end_ts" \
        'select(.consumers) | select(.host.timestamp >= ($s | tonumber) and .host.timestamp < ($e | tonumber)) |
         . as $rec | ([.consumers[] | select((.exe | test("scaphandre")) and .consumption > 0)] |
         if length == 0 then empty else . end) |
         {consumption: (map(.consumption) | add), total: $rec.host.consumption,
          timestamp: first.timestamp, pid: first.pid}' \
        | sed '$!s/}$/},/g' 2>/dev/null)]" \
        > "./data/overhead/$exp_num.json"
}

_extract() {
    echo "=== Extracting data ==="
    mkdir -p ./data/socket ./data/consumer ./data/host ./data/overhead

    local start_timestamps=()
    while IFS=',' read -r _exp start _rest; do
        [[ -n "$start" ]] && start_timestamps+=("$start")
    done < <(awk -F, 'NR>1 {print $1, $2}' OFS=',' ./data/timestamps.csv)

    local num=${#start_timestamps[@]}
    local next=1
    for existing_dir in ./data/socket ./data/consumer ./data/host ./data/overhead; do
        local m; m=$(_get_max_experiment_number "$existing_dir")
        (( m >= next )) && next=$(( m + 1 ))
    done

    for (( i=0; i<num; i++ )); do
        local exp_num=$(( next + i ))
        local current_start="${start_timestamps[$i]}"
        local current_end
        if (( i + 1 < num )); then
            current_end="${start_timestamps[$(( i + 1 ))]}"
        else
            current_end=9999999999
        fi
        _extract_experiment_data "$current_start" "$current_end" "$exp_num"
    done
    echo "  Extracted ${num} experiment(s) starting at ${next}"
}

# ─── Plotting ──────────────────────────────────────────────────────────────────

_run_plots() {
    local extra_args=("$@")
    echo "=== Generating plots ==="
    local data_dir="./data"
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
    echo "Plots saved to ./data/"
}

# ─── Entry point ─────────────────────────────────────────────────────────────

# ─── Argument parsing ─────────────────────────────────────────────────────────

TAG=""
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag) TAG="$2"; shift 2 ;;
        -h|--help)
            echo "Usage: $0 [--tag <tag>] [N]"
            echo "       $0 plot [extra-args]"
            echo ""
            echo "  N           Number of experiments (default: 1)"
            echo "  --tag <t>   Compile scaphandre from git tag before running"
            echo "  plot        Re-generate plots from existing data"
            exit 0
            ;;
        *) POSITIONAL+=("$1"); shift ;;
    esac
done
set -- "${POSITIONAL[@]+"${POSITIONAL[@]}"}"

_load_env

# ── plot-only mode ─────────────────────────────────────────────────────────────
if [[ "${1:-}" == "plot" ]]; then
    shift
    _extract
    _run_plots "$@"
    [[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" data/
    exit 0
fi

[[ -n "$TAG" ]] && DVFS_TAG="$TAG"

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 [--tag <tag>] [N]"
    echo "       $0 plot [extra-args]"
    exit 1
fi

_ensure_binaries
_check_prerequisites

stress_duration=$(( DVFS_STEPS * DVFS_STEP_DURATION ))
per_exp=$(( DVFS_PRE_STRESS + stress_duration + DVFS_PRE_STRESS ))
estimated=$(( (N * per_exp) / 60 ))

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  DVFS Test — ${N} experiment(s)"
printf "  Estimated total time: ~%d minutes\n" "$estimated"
echo "  CPU topology: WORKLOAD=cpu${WORKLOAD_CPU}  IDLE=cpu${IDLE_CPU}  IRQ_SINK=cpu${IRQ_CPU}"
echo "  Steps: ${DVFS_STEPS}  Step duration: ${DVFS_STEP_DURATION}s  Pre/post idle: ${DVFS_PRE_STRESS}s"
echo "  Frequency walk (KHz):"
for (( s=0; s<DVFS_STEPS; s++ )); do
    printf "    Step %d: cpu%s → %d MHz  |  cpu%s → %d MHz\n" \
        "$(( s + 1 ))" "$WORKLOAD_CPU" "$(( STEP_FREQS_KHZ[s] / 1000 ))" \
        "$IDLE_CPU" "$(( STEP_FREQS_KHZ[DVFS_STEPS - 1 - s] / 1000 ))"
done
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

_reduce_noise

mkdir -p ./data
printf 'experiment,start,stressor,stopped,post\n' > ./data/timestamps.csv
printf 'experiment,step,ts,workload_cpu,idle_cpu,workload_freq_khz,idle_freq_khz\n' > ./data/dvfs_steps.csv
> ./data/energy.json

echo "Starting energy measurement..."
./bin/scaphandre -vvvv json --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>/dev/null &
scaphandre_pid=$!
echo "Scaphandre PID: ${scaphandre_pid}. Initializing 2s..."
sleep 2

for i in $(seq 1 "$N"); do
    _run_experiment "$i"
done

echo "Stopping energy measurement..."
kill "$scaphandre_pid" 2>/dev/null || true
wait "$scaphandre_pid" 2>/dev/null || true

_extract
_restore_noise
_run_plots

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" data/

echo ""
echo "Done. Results in ./data/"
echo "Re-plot anytime:  ./test.sh plot [extra-args]"
