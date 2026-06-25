#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# compare.sh — Unified Scaphandre version comparison script
#
# Usage:
#   ./compare.sh <N>          Run N experiments per version (full pipeline)
#   ./compare.sh plot [ARGS]  Re-generate plots only, passing ARGS to plotter
#
# All configuration is read from .env (copy .env.example and configure per
# system). Required variables:
#   WORKLOAD_CPU      — single logical CPU for the stressor (isolcpus target)
#   IDLE_CPUS         — comma-separated logical CPUs to hold idle (C-state targets)
#   IRQ_CPU           — single logical CPU to receive all pinned IRQs
#
# Timing variables (set in .env, defaults below):
#   PRE_STRESS        — idle window before stressor starts and after it stops (s)
#   OBSERVATION       — each of the three in-stress observation windows (s)
#                       STRESS_DURATION is derived as OBSERVATION * 3.
#   WARMUP_DURATION   — warm-up duration before each version's experiments (s)
#   FREQUENCY         — locked frequency for workload core (MHz)
#
# Optional:
#   SEED              — RNG seed for schedule randomisation (default: 42)
#
# Per-experiment timeline:
#
#   |<-- PRE_STRESS -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- PRE_STRESS -->|
#   idle               stressor starts     C-states OFF        C-states ON         stressor killed    idle
#
# NOTE: 30 experiments per version is strongly recommended for statistical
#       reliability.
# ─────────────────────────────────────────────────────────────────────────────

NUM_VERSIONS=2

# Timing defaults (overridden by .env)
PRE_STRESS=60
OBSERVATION=60
WARMUP_DURATION=300
FREQUENCY=2000
SEED=42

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

    STRESS_DURATION=$(( OBSERVATION * 3 ))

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

    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]      || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    [[ "$IRQ_CPU" != "$WORKLOAD_CPU" ]] || {
        echo "ERROR: IRQ_CPU ($IRQ_CPU) and WORKLOAD_CPU ($WORKLOAD_CPU) cannot be the same core."
        exit 1
    }

    [[ "$FREQUENCY" =~ ^[0-9]+$ ]] || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    IRQ_AFFINITY_MASK=$(printf '%x' $(( 1 << IRQ_CPU )))
    local num_cpus
    num_cpus=$(nproc --all)
    ALL_CPU_MASK=$(printf '%x' $(( (1 << num_cpus) - 1 )))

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
    # Per version: warmup + N*(PRE_STRESS + STRESS_DURATION + PRE_STRESS)
    local per_version=$(( WARMUP_DURATION + n * (PRE_STRESS + STRESS_DURATION + PRE_STRESS) ))
    echo $(( NUM_VERSIONS * per_version / 60 ))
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
    sudo swapoff -a 2>/dev/null && echo "  Swap disabled." || echo "  WARNING: swapoff failed (may not have swap)."
    echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor >/dev/null
    echo 1 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true
    if command -v brightnessctl &>/dev/null; then
        brightnessctl set "10%" 2>/dev/null || true
        pkill -SIGRTMIN+1 i3blocks 2>/dev/null || true
    fi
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

    echo "  Locking CPU ${WORKLOAD_CPU} to ${FREQUENCY} MHz"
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
        mkdir -p "versions/$v/socket" "versions/$v/consumer" "versions/$v/host" "versions/$v/overhead" "versions/$v/cores" "versions/$v/expected" "versions/$v/cores_sum"
    done
    mkdir -p data/socket data/consumer data/host data/overhead
}

_reset_data() {
    printf 'start,stressor,disabled,enabled,stopped,post_stop\n' > data/timestamps.csv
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
        ../stress-ng \
        -c 1 -t "${WARMUP_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    echo "Warmup complete."
}

_run_experiment() {
    local idx=$1
    echo "  [exp ${idx}] start"

    # ── Window 0: pre-stressor idle baseline ─────────────────────────────────
    local TS_START
    TS_START=$(date +%s)
    echo "  [exp ${idx}] pre-stress idle (${PRE_STRESS}s)"
    sleep "${PRE_STRESS}"

    # ── Window 1: stressor running, C-states untouched ───────────────────────
    echo "  [exp ${idx}] launching stress-ng on CPU ${WORKLOAD_CPU}, observing (${OBSERVATION}s)"
    local TS_STRESSOR
    TS_STRESSOR=$(date +%s)
    taskset -c "${WORKLOAD_CPU}" \
        ../stress-ng \
        -c 1 -t "${STRESS_DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid=$!
    sleep "${OBSERVATION}"

    # ── Window 2: C-states disabled ───────────────────────────────────────────
    echo "  [exp ${idx}] disabling C-states on (${IDLE_CPU_ARRAY[*]}), observing (${OBSERVATION}s)"
    local TS_DISABLED
    TS_DISABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
    sleep "${OBSERVATION}"

    # ── Window 3: C-states re-enabled ─────────────────────────────────────────
    echo "  [exp ${idx}] enabling C-states, observing (${OBSERVATION}s)"
    local TS_ENABLED
    TS_ENABLED=$(date +%s)
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    sleep "${OBSERVATION}"

    # ── Post-stop idle window ─────────────────────────────────────────────────
    echo "  [exp ${idx}] stopping stressor, observing post-stress idle (${PRE_STRESS}s)"
    kill "$stress_pid" 2>/dev/null || true
    wait "$stress_pid" 2>/dev/null || true
    local TS_STOPPED
    TS_STOPPED=$(date +%s)
    sleep "${PRE_STRESS}"
    local TS_POST_STOP
    TS_POST_STOP=$(date +%s)

    printf '%s,%s,%s,%s,%s,%s\n' \
        "$TS_START" "$TS_STRESSOR" "$TS_DISABLED" "$TS_ENABLED" "$TS_STOPPED" "$TS_POST_STOP" \
        >> data/timestamps.csv
    echo "  [exp ${idx}] done"
}

_run_plots() {
    local extra_args=("$@")
    echo "=== Generating plots ==="
    for v in 1 2; do
        local dir="versions/$v"
        [[ -d "$dir" ]] || { echo "  Skipping v$v (no data)"; continue; }
        echo "  Version $v..."
        for metric in socket host; do
            venv/bin/python ../scripts/plot.py \
                --data-dir "$dir" --input-dir "$dir/$metric" \
                --metrics consumption,activation,idle,background \
                --output "$dir/consumption_${metric}.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
        done
        venv/bin/python ../scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/socket" \
            --metrics core_domain_consumption,core_domain_background \
            --output "$dir/consumption_core_domain.png" \
            "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
        for metric in consumer overhead; do
            venv/bin/python ../scripts/plot.py \
                --data-dir "$dir" --input-dir "$dir/$metric" \
                --metrics consumption \
                --output "$dir/consumption_${metric}.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
        done
        venv/bin/python ../scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/expected" \
            --metrics expected,consumption \
            --output "$dir/consumption_expected.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        for core_dir in "$dir/cores/"/*/; do
            [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
            venv/bin/python ../scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics consumption \
                --output "$core_dir/consumption.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
            venv/bin/python ../scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics proportion \
                --output "$core_dir/proportion.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
            venv/bin/python ../scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics coefficient \
                --output "$core_dir/coefficient.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
            venv/bin/python ../scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics coefficient_diff,power_change_microwatts \
                --output "$core_dir/coef_diff_vs_power_change.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
            venv/bin/python ../scripts/plot.py \
                --data-dir "$dir" --input-dir "$core_dir" \
                --metrics proportion_ratio \
                --y-label "Ratio" \
                --output "$core_dir/proportion_ratio.png" \
                "${extra_args[@]+"${extra_args[@]}"}"
        done
        venv/bin/python ../scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/cores/agg" \
            --metrics avg_proportion_ratio \
            --y-label "Ratio" \
            --output "$dir/cores/agg/avg_proportion_ratio.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python ../scripts/plot.py \
            --data-dir "$dir" --input-dir "$dir/cores_sum" \
            --metrics cores_sum,reference \
            --output "$dir/consumption_cores_sum.png" \
            "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
        echo "  → versions/$v/consumption_{socket,consumer,host,overhead}.png + cores/*/{consumption,proportion,coefficient}.png"
    done
    echo "Plots done."
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    _run_plots "$@"
    [[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" versions/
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
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  CPU topology: WORKLOAD=${WORKLOAD_CPU}  IDLE=${IDLE_CPU_ARRAY[*]}  IRQ_SINK=${IRQ_CPU}"
echo "  Frequency: ${FREQUENCY} MHz (restore range: ${HW_FREQ_MIN_MHZ}–${HW_FREQ_MAX_MHZ} MHz)"
echo "  Timings: PRE_STRESS=${PRE_STRESS}s  OBSERVATION=${OBSERVATION}s  STRESS_DURATION=${STRESS_DURATION}s (derived)  WARMUP=${WARMUP_DURATION}s  SEED=${SEED}"
if (( N < 30 )); then
    echo ""
    echo "  ⚠  30 experiments per version is strongly recommended for"
    echo "     statistical reliability. Estimated time for N=30: ~${TIME_30} min (~$(( TIME_30 / 60 ))h)."
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 4

_check_prerequisites

TS=$(date +%Y%m%d_%H%M%S)
for v in 1 2; do
    if [[ -d "versions/$v" ]] && compgen -G "versions/$v/*" >/dev/null 2>&1; then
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
echo "(Each version appears ${N} times; ordering mitigates thermal/idle history bias)"
echo ""

v1_slots=(); v2_slots=(); slot=0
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

    if (( v == 1 )); then slots=("${v1_slots[@]}"); else slots=("${v2_slots[@]}"); fi

    exp_idx=0
    for slot in "${slots[@]}"; do
        exp_idx=$(( exp_idx + 1 ))
        echo ""
        echo "Version $v — experiment ${exp_idx}/${N} (global slot ${slot})"
        _run_experiment "${exp_idx}"
    done

    echo ""
    echo "Stopping scaphandre..."
    kill "$SC_PID" 2>/dev/null || true
    wait "$SC_PID" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    echo "Saving version $v results..."
    cp data/timestamps.csv data/energy.json "versions/$v/" 2>/dev/null || true
    cp data/socket/*.json   "versions/$v/socket/"   2>/dev/null || true
    cp data/consumer/*.json "versions/$v/consumer/" 2>/dev/null || true
    cp data/host/*.json     "versions/$v/host/"     2>/dev/null || true
    cp data/overhead/*.json "versions/$v/overhead/" 2>/dev/null || true
    mkdir -p "versions/$v/expected"
    cp data/expected/*.json "versions/$v/expected/" 2>/dev/null || true
    for core_dir in data/cores/*/; do
        core_id=$(basename "$core_dir")
        mkdir -p "versions/$v/cores/$core_id"
        cp "$core_dir"*.json "versions/$v/cores/$core_id/" 2>/dev/null || true
    done
    mkdir -p "versions/$v/cores_sum"
    cp data/cores_sum/*.json "versions/$v/cores_sum/" 2>/dev/null || true

    _restore_noise
done

echo ""
echo "════════════════════════════════════════════════════"
echo "  Generating plots"
echo "════════════════════════════════════════════════════"
_run_plots

echo ""
echo "Done. Results in versions/1/ and versions/2/"
echo "Re-plot anytime:  ./compare.sh plot [extra-args]"

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" versions/
