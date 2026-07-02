#!/bin/bash
# set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# validation.sh — Scaphandre attribution validation (METRION-inspired)
#
# Measures scaphandre's per-process power attribution accuracy by comparing
# attributed consumption to total input power during a controlled workload.
# Non-essential cgroups are frozen to reduce system noise.
#
# Usage:
#   ./validation.sh <N>          Run N experiments per tag (full pipeline)
#   ./validation.sh plot [ARGS]  Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM            — hardware identifier, used in output paths
#   WORKLOAD_CPU      — fallback default for VALIDATION_WORKLOAD_CPU
#   IDLE_CPUS         — idle CPU list
#   IRQ_CPU           — IRQ sink CPU
#
# Optional .env variables:
#   VALIDATION_WORKLOAD_CPU — CPU for the validation stressor; this core and
#                              its auto-detected SMT sibling are left uncapped
#                              under the ondemand governor while all others are
#                              capped to min freq. Defaults to WORKLOAD_CPU.
#   VALIDATION_PRE_STRESS   — idle before/after stress (default: 60)
#   VALIDATION_OBSERVATION  — stress observation window (default: 60)
#   ESSENTIAL_CGROUPS       — cgroups to exclude from freezing
#                             default: init.scope system.slice user.slice
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── Validation-specific defaults ─────────────────────────────────────────────
VALIDATION_PRE_STRESS=60
VALIDATION_OBSERVATION=60

ESSENTIAL_CGROUPS=(
    init.scope
    system.slice
    user.slice
)

TAGS=(
    # v_ebpf_vis
    v_validation
    v1
)

RESERVED_BIN_NAMES=(scaphandre v2)

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || {
        echo "ERROR: .env not found."
        echo "  Copy .env.example to .env and configure for this system."
        exit 1
    }
    source "$env_file"

    for var in SYSTEM WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done

    _parse_idle_cpus
    _compute_masks

    VALIDATION_WORKLOAD_CPU="${VALIDATION_WORKLOAD_CPU:-$WORKLOAD_CPU}"
    VALIDATION_MASK="${VALIDATION_MASK:-11}"
    [[ "$VALIDATION_WORKLOAD_CPU" =~ ^[0-9]+$ ]] || {
        echo "ERROR: VALIDATION_WORKLOAD_CPU must be a single integer"; exit 1;
    }
    _read_hw_freq "$VALIDATION_WORKLOAD_CPU"

    # Auto-detect SMT sibling of the validation stressor CPU (left uncapped
    # and taken offline during experiments, then brought back online).
    local siblings
    siblings=$(cat "/sys/devices/system/cpu/cpu${VALIDATION_WORKLOAD_CPU}/topology/thread_siblings_list" 2>/dev/null || true)
    if [[ -z "$siblings" ]]; then
        echo "ERROR: Cannot read thread_siblings_list for CPU ${VALIDATION_WORKLOAD_CPU}."
        exit 1
    fi
    VALIDATION_WORKLOAD_ADJACENT=$(echo "$siblings" | tr ',' '\n' | grep -v "^${VALIDATION_WORKLOAD_CPU}$" | head -1)
    if [[ -z "$VALIDATION_WORKLOAD_ADJACENT" ]]; then
        echo "WARNING: CPU ${VALIDATION_WORKLOAD_CPU} has no SMT sibling."
        VALIDATION_WORKLOAD_ADJACENT="$VALIDATION_WORKLOAD_CPU"
    fi

    VALIDATION_PRE_STRESS="${VALIDATION_PRE_STRESS:-60}"
    VALIDATION_OBSERVATION="${VALIDATION_OBSERVATION:-60}"
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    local per_experiment=$(( VALIDATION_PRE_STRESS + VALIDATION_OBSERVATION + 10 + VALIDATION_PRE_STRESS ))
    local per_tag=$(( n * per_experiment ))
    echo $(( num_tags * per_tag / 60 ))
}

_is_reserved() {
    local name=$1
    for r in "${RESERVED_BIN_NAMES[@]}"; do
        [[ "$name" == "$r" ]] && return 0
    done
    return 1
}

_ensure_binaries() {
    local scaphandre_dir="../scaphandre"
    local missing=()
    for tag in "${TAGS[@]}"; do
        [[ -f "bin/$tag" ]] || missing+=("$tag")
    done
    [[ ${#missing[@]} -eq 0 ]] && return 0

    echo "Missing binaries: ${missing[*]}"
    [[ -d "$scaphandre_dir" ]] || { echo "ERROR: $scaphandre_dir not found."; exit 1; }

    mkdir -p bin

    _validation_orig_commit=$(git -C "$scaphandre_dir" rev-parse HEAD)
    _validation_orig_branch=$(git -C "$scaphandre_dir" symbolic-ref --short HEAD 2>/dev/null || echo "")

    _validation_restore_repo() {
        if [[ -n "$_validation_orig_branch" ]]; then
            git -C "$scaphandre_dir" checkout "$_validation_orig_branch" 2>/dev/null || true
        else
            git -C "$scaphandre_dir" checkout main 2>/dev/null || git -C "$scaphandre_dir" checkout master 2>/dev/null || true
        fi
    }
    trap _validation_restore_repo EXIT

    for tag in "${missing[@]}"; do
        _is_reserved "$tag" && { echo "ERROR: tag '$tag' clashes with a reserved bin/ name."; exit 1; }
        echo "=== Compiling $tag ==="
        git -C "$scaphandre_dir" checkout "$tag"
        if ! cargo build --release --manifest-path "$scaphandre_dir/Cargo.toml"; then
            echo "ERROR: cargo build failed for tag $tag"
            exit 1
        fi
        cp "$scaphandre_dir/target/release/scaphandre" "bin/$tag"
        chmod +x "bin/$tag"
        echo "  → bin/$tag"
    done

    trap - EXIT
    _validation_restore_repo
}

_compute_timeout() {
    echo $(( 2 + N * ( VALIDATION_PRE_STRESS + VALIDATION_OBSERVATION + VALIDATION_PRE_STRESS ) + 30 ))
}

_init_dirs() {
    mkdir -p ./data/consumer ./data/socket ./data/host ./data/overhead ./data/validation

    echo "Cleaning up timestamp files and energy data..."
    > ./data/energy.json
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json ./data/validation/*.json 2>/dev/null || true
}

# ── Cgroup noise reduction ────────────────────────────────────────────────────

_freeze_cgroups() {
    echo "Freezing non-essential cgroups..."
    for cg in /sys/fs/cgroup/*/cgroup.freeze; do
        local name
        name=$(basename "$(dirname "$cg")")
        for e in "${ESSENTIAL_CGROUPS[@]}"; do
            [[ "$name" == "$e" ]] && continue 2
        done
        echo 1 | sudo tee "$cg" > /dev/null 2>&1 || true
    done
}

_thaw_cgroups() {
    echo "Thawing cgroups..."
    for cg in /sys/fs/cgroup/*/cgroup.freeze; do
        echo 0 | sudo tee "$cg" > /dev/null 2>&1 || true
    done
}

_offline_adjacent() {
    local cpu=$VALIDATION_WORKLOAD_ADJACENT
    if [[ "$(cat "/sys/devices/system/cpu/cpu${cpu}/online" 2>/dev/null)" == "1" ]]; then
        echo 0 | sudo tee "/sys/devices/system/cpu/cpu${cpu}/online" > /dev/null 2>&1 || true
    fi
}

_online_adjacent() {
    local cpu=$VALIDATION_WORKLOAD_ADJACENT
    echo 1 | sudo tee "/sys/devices/system/cpu/cpu${cpu}/online" > /dev/null 2>&1 || true
}

# ── Experiment ─────────────────────────────────────────────────────────────────

_run_experiment() {
    freq=$(( HW_FREQ_MAX_MHZ / 2 ))
    echo "  Setting ondemand governor, capping all cores to freq ${freq}MHz, disabling C-states across the system..."
    cpupower frequency-set -g ondemand -u "${freq}MHz" -d "${freq}MHz"
    cpupower idle-set -D 0 2>/dev/null || true

    local experiment_index=$1

    echo "=== Validation Experiment ${experiment_index} ==="

    local TS_START
    TS_START=$(date +%s)
    echo "  [1] Idle baseline (${VALIDATION_PRE_STRESS}s)..."
    sleep "${VALIDATION_PRE_STRESS}"

    local TS_STRESS_START
    TS_STRESS_START=$(date +%s)

    local observation
    observation=$(( VALIDATION_OBSERVATION + 10 ))
    echo "  [2] Starting stress-ng on CPU ${VALIDATION_WORKLOAD_CPU} (${observation}s)..."

    echo "  Setting ondemand governor, removing cap on all cores, enabling C-states across the system..."
    cpupower frequency-set -g ondemand
    cpupower idle-set --enable-all 2>/dev/null || true

    # echo "  Exempting workload cpu and adjacent cpu from frequency and C-state policy"
    # cpupower -c "$VALIDATION_WORKLOAD_CPU" frequency-set \
    #     -g performance -u "${FREQUENCY}MHz" -d "${FREQUENCY}MHz"
    # cpupower -c "$VALIDATION_WORKLOAD_CPU" idle-set --enable-all 2>/dev/null || true
    #
    # if [[ "$VALIDATION_WORKLOAD_ADJACENT" != "$VALIDATION_WORKLOAD_CPU" ]]; then
    #     cpupower -c "$VALIDATION_WORKLOAD_ADJACENT" frequency-set \
    #         -g performance -u "${FREQUENCY}MHz" -d "${FREQUENCY}MHz"
    #     cpupower -c "$VALIDATION_WORKLOAD_ADJACENT" idle-set --enable-all 2>/dev/null || true
    # fi

    sleep 10

    echo "Starting workload..."
    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( VALIDATION_OBSERVATION + 2 ))s" --taskset "${VALIDATION_WORKLOAD_CPU}" --cpu-method prime -q &
    _record_stressor_pid "tmp_pid" "${VALIDATION_WORKLOAD_CPU}"
    local stress_ppid=$!
    local stress_pid
    stress_pid=$(tail -1 "./data/tmp_pid.txt")

    sleep "${VALIDATION_OBSERVATION}"


    kill "$stress_pid" "$stress_ppid" 2>/dev/null || true
    wait "$stress_pid" 2>/dev/null || true
    local TS_STRESS_STOP
    TS_STRESS_STOP=$(date +%s)

    echo "  [3] Idle recovery (${VALIDATION_PRE_STRESS}s)..."
    sleep "${VALIDATION_PRE_STRESS}"
    local TS_END
    TS_END=$(date +%s)

    echo "${TS_START},${TS_STRESS_START},${TS_STRESS_STOP},${TS_END}" >> ./data/timestamps.csv
    echo "  Validation Experiment ${experiment_index} done."
}

# ── Consumer-to-power matching ────────────────────────────────────────────────

_extract_validation_consumers() {
    local data_dir="${1:-./data}"
    echo "Extracting validation consumer-to-power matches..."

    mkdir -p "$data_dir/validation/old"
    if ls "$data_dir/validation"/*.json &>/dev/null 2>/dev/null; then
        mv "$data_dir/validation"/*.json "$data_dir/validation/old/" 2>/dev/null || true
    fi

    # Determine total field: prefer core_domain_consumption, fall back to socket consumption
    local total_field="consumption"
    local sample_socket
    # sample_socket=$(ls "$data_dir/socket"/*.json 2>/dev/null | head -1)
    # if [[ -n "$sample_socket" ]]; then
    #     if jq -e 'any(.core_domain_consumption != null)' "$sample_socket" > /dev/null 2>&1; then
    #         total_field="core_domain_consumption"
    #     fi
    # fi

    # Read timestamps: start, stress_start, stress_stop
    local start_ts=() stress_start_ts=() stress_stop_ts=()
    while IFS=, read -r t_start t_stress_start t_stress_stop _; do
        [[ -n "$t_stress_start" && "$t_stress_start" != "stress_start" ]] || continue
        start_ts+=("$t_start")
        stress_start_ts+=("$t_stress_start")
        stress_stop_ts+=("$t_stress_stop")
    done < "$data_dir/timestamps.csv"

    local n=${#stress_start_ts[@]}
    [[ $n -eq 0 ]] && return

    # Get sorted experiment numbers from socket output
    local sorted_exps=()
    for f in "$data_dir/socket"/*.json; do
        [[ -f "$f" ]] || continue
        local num
        num=$(basename "$f" .json)
        [[ "$num" =~ ^[0-9]+$ ]] && sorted_exps+=("$num")
    done
    IFS=$'\n' sorted_exps=($(sort -n <<<"${sorted_exps[*]}"))
    unset IFS
    [[ ${#sorted_exps[@]} -eq 0 ]] && sorted_exps=($(seq 1 "$n"))

    for i in $(seq 0 $((n - 1))); do
        local exp_num="${sorted_exps[$i]}"
        local t_start="${start_ts[$i]}"
        local s_start="${stress_start_ts[$i]}"
        local s_stop="${stress_stop_ts[$i]}"

        [[ -f "$data_dir/consumer/${exp_num}.json" ]] || continue
        [[ -f "$data_dir/socket/${exp_num}.json" ]] || continue

        # Compute idle baseline: robust mean (IQR) of total_field in [start, stress_start)
        local idle_mean
        idle_mean=$(python3 -c "
import json, sys
sys.path.insert(0, 'scripts')
from stats_utils import robust_mean
with open('$data_dir/socket/${exp_num}.json') as f:
    data = json.load(f)
vals = [r.get('$total_field') for r in data if $t_start <= r.get('timestamp', 0) < $s_start and r.get('$total_field') is not None]
print(robust_mean(vals))
")

        # Join consumer and socket records by timestamp within [stress_start, stress_stop),
        # subtract idle baseline from consumption to get workload-only power delta
        jq -s \
            --argjson s "$s_start" \
            --argjson e "$s_stop" \
            --argjson idle "$idle_mean" \
            --arg total "$total_field" \
        '
        .[0] as $consumers |
        .[1] as $sockets |
        $consumers |
        map(select(.timestamp >= $s and .timestamp < $e)) |
        group_by(.timestamp / 2 | floor) |
        map(
            (.[0].timestamp / 2 | floor * 2) as $bucket |
            (first($sockets[] | select((.timestamp / 2 | floor * 2) == $bucket)) // null) as $sock |
            ($sock // {}) as $s |
            {
                timestamp: $bucket,
                consumer_consumption: (map(.consumption) | add),
                consumption: (($s[$total] // 0) - $idle),
                consumption_core: (if $s.core_domain_consumption == null then null else $s.core_domain_consumption - $idle end),
                consumption_socket: (if $s.consumption == null then null else $s.consumption - $idle end)
            }
        )
        ' \
        "$data_dir/consumer/${exp_num}.json" \
        "$data_dir/socket/${exp_num}.json" \
        > "$data_dir/validation/${exp_num}.json" || true

        local count
        count=$(jq length "$data_dir/validation/${exp_num}.json" 2>/dev/null || echo "0")
        echo "  → validation/${exp_num}.json ($count matched records, idle_baseline=$idle_mean)"
    done
}

# ── Plotting ───────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="validation/data/${SYSTEM}/${tag}"
    [[ -d "$data_dir" ]] || { echo "  No data for $tag, skipping plots."; return; }
    echo "  Plotting $tag..."
    for metric in socket host; do
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/$metric" \
            --metrics consumption,activation,idle,background \
            --output "$data_dir/consumption_${metric}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/socket" \
        --metrics core_domain_consumption,core_domain_background \
        --output "$data_dir/consumption_core_domain.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    for metric in consumer overhead; do
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/$metric" \
            --metrics consumption \
            --output "$data_dir/consumption_${metric}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    for core_dir in "$data_dir/cores/"/*/; do
        [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics consumption \
            --output "$core_dir/consumption.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    if [[ -d "$data_dir/cores_sum" ]]; then
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/cores_sum" \
            --metrics cores_sum,reference \
            --output "$data_dir/consumption_cores_sum.png" \
            "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    fi

    # Matched consumer-vs-total plot
    local validation_dir="$data_dir/validation"
    if [[ -d "$validation_dir" ]] && ls "$validation_dir"/*.json 2>/dev/null; then
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --metrics consumer_consumption,consumption \
            --output "$data_dir/consumption_validation.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
}

_curate_graphs() {
    local tag=$1
    local src="validation/data/${SYSTEM}/${tag}"
    local dst="validation/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_socket.png consumption_consumer.png \
             consumption_overhead.png consumption_core_domain.png consumption_validation.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
    for metric in consumption; do
        local idle_core="${IDLE_CPU_ARRAY[0]}"
        local idle_plot="$src/cores/${idle_core}/${metric}.png"
        [[ -f "$idle_plot" ]] && cp "$idle_plot" "${dst}/${metric}_core_idle_${idle_core}.png"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="validation/data/${SYSTEM}/${tag}"
    local results_dir="validation/results/${SYSTEM}/${tag}"
    local validation_dir="$data_dir/validation"
    [[ -d "$validation_dir" ]] || return 0
    mkdir -p "$results_dir"

    echo "  Computing validation attribution metrics..."
    {
        echo "=== Attribution ratio (consumer_consumption / consumption, via report_overhead.py) ==="
        venv/bin/python scripts/report_overhead.py \
            --no-timestamps \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --field consumer_consumption \
            --total-field consumption \
            --metrics percentage 2>&1 || true
        echo ""
        echo "=== Relative error ((consumption - consumer_consumption) / consumption * 100, + MAPE, via report_error.py) ==="
        venv/bin/python scripts/report_error.py \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --field consumer_consumption \
            --reference consumption \
            --metric relative_error 2>&1 || true
    } > "$results_dir/metrics"
    echo "  → Metrics saved to $results_dir/metrics"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    for tag in "${TAGS[@]}"; do
        _run_tag_plots "$tag" "$@"
        _report_metrics "$tag"
        _curate_graphs "$tag"
    done
    exit 0
fi

if [[ "${1:-}" == "extract" ]]; then
    shift
    for tag in "${TAGS[@]}"; do
        d="validation/data/${SYSTEM}/${tag}"
        if [[ ! -d "$d" ]]; then
            echo "No data for $tag at $d, skipping"
            continue
        fi
        echo "=== Re-extracting validation for $tag ==="
        _extract_validation_consumers "$d"
        _report_metrics "$tag"
    done
    exit 0
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 <N>  or  $0 plot [plot-args]"
    exit 1
fi

_ensure_binaries
echo "Archiving existing data and results..."
_archive_all_existing "validation"

_check_governor
_check_isolcpus "$VALIDATION_WORKLOAD_CPU"

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Validation — ${N} experiment(s) per tag, ${#TAGS[@]} tags"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload CPU: ${VALIDATION_WORKLOAD_CPU}  |  Workload Adjacent: ${VALIDATION_WORKLOAD_ADJACENT}"
    echo "  Timings: PRE_STRESS=${VALIDATION_PRE_STRESS}s  OBSERVATION=${VALIDATION_OBSERVATION}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

[[ -f bin/scaphandre ]] && cp bin/scaphandre bin/scaphandre.bak

_restore_bin() {
    if [[ -f bin/scaphandre.bak ]]; then
        mv bin/scaphandre.bak bin/scaphandre
    fi
}
trap _restore_bin EXIT

for tag in "${TAGS[@]}"; do
    echo "════════════════════════════════════════════════════"
    echo "  TAG: $tag"
    echo "════════════════════════════════════════════════════"

    cp "bin/$tag" bin/scaphandre
    chmod +x bin/scaphandre

    sudo -v
    _reduce_noise
    _freeze_cgroups
    _init_dirs


    # Set ondemand governor and cap all cores to minimum frequency
    # except the validation stressor CPU and its adjacent SMT siblings
    # freq=$(( HW_FREQ_MAX_MHZ / 2 ))
    # echo "  Setting ondemand governor, capping all cores to freq ${freq}MHz, disabling C-states across the system..."
    # cpupower frequency-set -g ondemand -u "${freq}MHz" -d "${freq}MHz"
    # cpupower idle-set -D 0 2>/dev/null || true
    #
    # # _offline_adjacent
    # echo "  Exempting workload cpu and adjacent cpu from frequency and C-state policy"
    # cpupower -c "$VALIDATION_WORKLOAD_CPU" frequency-set \
    #     -g ondemand -u "${HW_FREQ_MAX_MHZ}MHz" -d "${HW_FREQ_MIN_MHZ}MHz"
    # cpupower -c "$VALIDATION_WORKLOAD_CPU" idle-set --enable-all 2>/dev/null || true
    #
    # if [[ "$VALIDATION_WORKLOAD_ADJACENT" != "$VALIDATION_WORKLOAD_CPU" ]]; then
    #     cpupower -c "$VALIDATION_WORKLOAD_ADJACENT" frequency-set \
    #         -g ondemand -u "${HW_FREQ_MAX_MHZ}MHz" -d "${HW_FREQ_MIN_MHZ}MHz"
    #     cpupower -c "$VALIDATION_WORKLOAD_ADJACENT" idle-set --enable-all 2>/dev/null || true
    # fi

    # Restrict device workqueues to housekeeping CPUs (0,4) to avoid kworker noise
    echo "Removing extra noise from CPUs to system CPUs..."
    scsi_mask=$(cat /sys/bus/workqueue/devices/scsi_tmf_*/cpumask)
    writeback_mask=$(cat /sys/bus/workqueue/devices/writeback/cpumask)
    for wq in /sys/bus/workqueue/devices/scsi_tmf_*/cpumask \
              /sys/bus/workqueue/devices/writeback/cpumask; do
        echo $VALIDATION_MASK | sudo tee "$wq" > /dev/null 2>&1 || true
    done

    timeout=$(_compute_timeout)
    echo "Starting energy measurement tool (timeout=${timeout}s)..."
    ./bin/scaphandre -vvvv json -t "${timeout}" \
        --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    scaphandre_pid=$!
    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    sleep 2

    echo "start,stress_start,stress_stop,end" > ./data/timestamps.csv

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    echo "Waiting for scaphandre to finish..."
    wait "$scaphandre_pid" 2>/dev/null || true
    kill -0 "$scaphandre_pid" 2>/dev/null && kill -9 "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    _extract_validation_consumers "./data"

    local_data="validation/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"
    ./cleanup.sh

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _thaw_cgroups
    # _online_adjacent
    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in validation/results/${SYSTEM}/${tag}/"
done

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" validation/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./validation.sh plot [extra-args]"
