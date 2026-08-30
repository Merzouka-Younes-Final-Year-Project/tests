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
#   VALIDATION_WORKLOAD_CPU — CPU for the validation stressor. This is the
#                              source of truth for workload-core diagnostics.
#                              Defaults to WORKLOAD_CPU.
#   VALIDATION_PRE_STRESS   — idle before/after stress (default: 60)
#   VALIDATION_OBSERVATION  — stress observation window (default: 60)
#   VALIDATION_POLICY_SETTLE — settle time after applying validation CPU policy
#                              and before Scaphandre starts (default: 10)
#   ESSENTIAL_CGROUPS       — cgroups to exclude from freezing
#                             default: init.scope system.slice user.slice stress-ng.slice
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── Validation-specific defaults ─────────────────────────────────────────────
VALIDATION_PRE_STRESS=60
VALIDATION_OBSERVATION=60
VALIDATION_POLICY_SETTLE=10

ESSENTIAL_CGROUPS=(
    init.scope
    system.slice
    user.slice
    # stress-ng.slice must never be frozen: docker leaves it behind after each
    # run, and freezing it freezes every new stress-ng container at birth
    # (see _cleanup_stress_cgroup in common.sh).
    stress-ng.slice
)

TAGS=(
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
    VALIDATION_OBSERVER_CPU="${VALIDATION_OBSERVER_CPU:-$TARGET_CPU}"
    VALIDATION_MASK="${VALIDATION_MASK:-11}"
    [[ "$VALIDATION_WORKLOAD_CPU" =~ ^[0-9]+$ ]] || {
        echo "ERROR: VALIDATION_WORKLOAD_CPU must be a single integer"; exit 1;
    }
    _read_hw_freq "$VALIDATION_WORKLOAD_CPU"

    # Auto-detect SMT sibling of the validation stressor CPU for metadata and
    # diagnostics only. Validation must not offline this sibling: on AMD Zen 2,
    # that can make APERF/MPERF stop advancing for the whole physical core.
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
    VALIDATION_POLICY_SETTLE="${VALIDATION_POLICY_SETTLE:-10}"
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    local per_experiment=$(( VALIDATION_PRE_STRESS + VALIDATION_OBSERVATION + VALIDATION_PRE_STRESS ))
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

_robust_field_mean() {
    local json_file=$1
    local field=$2
    local start_ts=$3
    local stop_ts=$4

    python3 -c '
import json, sys
sys.path.insert(0, "scripts")
from stats_utils import robust_mean
path, field, start_ts, stop_ts = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4])
with open(path) as f:
    data = json.load(f)
vals = [
    r.get(field)
    for r in data
    if start_ts <= float(r.get("timestamp", 0)) < stop_ts and r.get(field) is not None
]
print(robust_mean(vals))
' "$json_file" "$field" "$start_ts" "$stop_ts"
}

_apply_validation_power_policy() {
    echo "Applying stable validation CPU policy before measurement..."
    echo "  Governor=userspace, frequency range=${HW_FREQ_MIN_MHZ}-${HW_FREQ_MIN_MHZ}MHz, C-states enabled"
    cpupower frequency-set -g userspace \
        -d "${HW_FREQ_MIN_MHZ}MHz" \
        -u "${HW_FREQ_MIN_MHZ}MHz" || true
    cpupower idle-set --enable-all || true
    echo "  Enabling Turbo Boost"
    _enable_turbo_boost
    echo "  Governor=ondemand, frequency range=${HW_FREQ_MIN_MHZ}-${HW_FREQ_MAX_MHZ}MHz, C-states enabled for Cores=${VALIDATION_WORKLOAD_CPU}"
    cpupower -c ${VALIDATION_WORKLOAD_CPU} frequency-set -g ondemand \
        -d "${HW_FREQ_MIN_MHZ}MHz" \
        -u "${HW_FREQ_MAX_MHZ}MHz" || cpupower frequency-set -g ondemand
    cpupower -c ${VALIDATION_WORKLOAD_CPU} idle-set --enable-all 2>/dev/null || true
    echo "  Settling ${VALIDATION_POLICY_SETTLE}s before Scaphandre starts..."
    sleep "${VALIDATION_POLICY_SETTLE}"
}

_write_validation_metadata() {
    local out="${1:-./data/run_metadata.env}"
    local siblings scaling_driver governor scaling_min scaling_max boost_state cstate_disabled

    siblings=$(cat "/sys/devices/system/cpu/cpu${VALIDATION_WORKLOAD_CPU}/topology/thread_siblings_list" 2>/dev/null || true)
    scaling_driver=$(_get_scaling_driver)
    governor=$(cat "/sys/devices/system/cpu/cpu${VALIDATION_WORKLOAD_CPU}/cpufreq/scaling_governor" 2>/dev/null || true)
    scaling_min=$(cat "/sys/devices/system/cpu/cpu${VALIDATION_WORKLOAD_CPU}/cpufreq/scaling_min_freq" 2>/dev/null || true)
    scaling_max=$(cat "/sys/devices/system/cpu/cpu${VALIDATION_WORKLOAD_CPU}/cpufreq/scaling_max_freq" 2>/dev/null || true)
    boost_state=$(cpupower frequency-info 2>/dev/null | awk '/boost state support/ {getline; s=$0; getline; print s " " $0; exit}' | xargs 2>/dev/null || true)
    cstate_disabled=$(find "/sys/devices/system/cpu/cpu${VALIDATION_WORKLOAD_CPU}/cpuidle" -maxdepth 2 -type f -name disable -exec sh -c 'printf "%s=" "$1"; cat "$1"' _ {} \; 2>/dev/null | paste -sd, - || true)

    {
        printf 'SYSTEM=%s\n' "$SYSTEM"
        printf 'VALIDATION_WORKLOAD_CPU=%s\n' "$VALIDATION_WORKLOAD_CPU"
        printf 'VALIDATION_WORKLOAD_ADJACENT=%s\n' "$VALIDATION_WORKLOAD_ADJACENT"
        printf 'VALIDATION_THREAD_SIBLINGS_LIST=%s\n' "$siblings"
        printf 'VALIDATION_MASK=%s\n' "$VALIDATION_MASK"
        printf 'VALIDATION_PRE_STRESS=%s\n' "$VALIDATION_PRE_STRESS"
        printf 'VALIDATION_OBSERVATION=%s\n' "$VALIDATION_OBSERVATION"
        printf 'VALIDATION_POLICY_SETTLE=%s\n' "$VALIDATION_POLICY_SETTLE"
        printf 'SCALING_DRIVER=%s\n' "$scaling_driver"
        printf 'SCALING_GOVERNOR=%s\n' "$governor"
        printf 'SCALING_MIN_FREQ_KHZ=%s\n' "$scaling_min"
        printf 'SCALING_MAX_FREQ_KHZ=%s\n' "$scaling_max"
        printf 'HW_FREQ_MIN_MHZ=%s\n' "$HW_FREQ_MIN_MHZ"
        printf 'HW_FREQ_MAX_MHZ=%s\n' "$HW_FREQ_MAX_MHZ"
        printf 'BOOST_STATE=%q\n' "$boost_state"
        printf 'CSTATE_DISABLE_FILES=%q\n' "$cstate_disabled"
    } > "$out"
    echo "  → Validation metadata saved to $out"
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

# ── Experiment ─────────────────────────────────────────────────────────────────

_run_experiment() {
    local experiment_index=$1

    echo "=== Validation Experiment ${experiment_index} ==="
    echo "  Workload CPU ${VALIDATION_WORKLOAD_CPU}; SMT sibling ${VALIDATION_WORKLOAD_ADJACENT} remains online."

    local TS_START
    TS_START=$(date +%s)
    echo "  [1] Idle baseline (${VALIDATION_PRE_STRESS}s)..."
    sleep "${VALIDATION_PRE_STRESS}"

    echo "  [2] Starting stress-ng on CPU ${VALIDATION_WORKLOAD_CPU} (${VALIDATION_OBSERVATION}s)..."

    local TS_STRESS_START
    TS_STRESS_START=$(date +%s)
    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( VALIDATION_OBSERVATION + 2 ))s" --taskset "${VALIDATION_WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_ppid=$!
    _record_stressor_pid "tmp_pid" "${VALIDATION_WORKLOAD_CPU}"
    local stress_pid
    stress_pid=$(tail -1 "./data/tmp_pid.txt")

    sleep "${VALIDATION_OBSERVATION}"


    kill "$stress_pid" "$stress_ppid" 2>/dev/null || true
    _wait_stressor_wrapper "$stress_ppid" "$(( VALIDATION_OBSERVATION + 2 + 15 ))" || true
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
    local tag="${2:-}"
    echo "Extracting validation consumer-to-power matches..."

    mkdir -p "$data_dir/validation/old"
    if ls "$data_dir/validation"/*.json &>/dev/null 2>/dev/null; then
        mv "$data_dir/validation"/*.json "$data_dir/validation/old/" 2>/dev/null || true
    fi

    # Select source folder and field based on tag
    local source_dir total_field
    if [[ "$tag" == "v1" ]]; then
        source_dir="host"
        total_field="consumption"
        echo "  Reference: host-level power (host/${total_field}) for tag=v1"
    else
        source_dir="socket"
        # Prefer core_domain_consumption, fallback to consumption
        local sample_file
        sample_file=$(ls "$data_dir/socket"/*.json 2>/dev/null | head -1)
        if [[ -n "$sample_file" ]] && jq -e 'any(.core_domain_consumption != null)' "$sample_file" > /dev/null 2>&1; then
            total_field="core_domain_consumption"
        else
            total_field="consumption"
        fi
        echo "  Reference: socket-level power (socket/${total_field}) for tag=${tag}"
    fi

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

    # Get sorted experiment numbers from source output
    local sorted_exps=()
    for f in "$data_dir/$source_dir"/*.json; do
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
        [[ -f "$data_dir/${source_dir}/${exp_num}.json" ]] || continue

        # Compute idle baseline from selected source
        local idle_mean
        idle_mean=$(_robust_field_mean "$data_dir/${source_dir}/${exp_num}.json" "$total_field" "$t_start" "$s_start")

        # Compute diagnostic idle baselines for other power domains
        local idle_socket_mean idle_host_mean
        if [[ -f "$data_dir/socket/${exp_num}.json" ]]; then
            idle_socket_mean=$(_robust_field_mean "$data_dir/socket/${exp_num}.json" "consumption" "$t_start" "$s_start")
        else
            idle_socket_mean=0
        fi
        if [[ -f "$data_dir/host/${exp_num}.json" ]]; then
            idle_host_mean=$(_robust_field_mean "$data_dir/host/${exp_num}.json" "consumption" "$t_start" "$s_start")
        else
            idle_host_mean=0
        fi

        # Join consumer and source records by timestamp within [stress_start, stress_stop),
        # subtract idle baseline from consumption to get workload-only power delta
        jq -s \
            --argjson s "$s_start" \
            --argjson e "$s_stop" \
            --argjson idle "$idle_mean" \
            --argjson idle_socket "$idle_socket_mean" \
            --argjson idle_host "$idle_host_mean" \
            --arg total "$total_field" \
        '
        .[0] as $consumers |
        .[1] as $records |
        $consumers |
        map(select(.timestamp >= $s and .timestamp < $e)) |
        group_by(.timestamp / 2 | floor) |
        map(
            (.[0].timestamp / 2 | floor * 2) as $bucket |
            (first($records[] | select((.timestamp / 2 | floor * 2) == $bucket)) // null) as $rec |
            ($rec // {}) as $r |
            {
                timestamp: $bucket,
                consumer_consumption: (map(.consumption) | add),
                consumption: (($r[$total] // 0) - $idle),
                consumption_socket: (if $r.consumption == null then null else $r.consumption - $idle_socket end),
                consumption_host: (if $r.consumption == null then null else $r.consumption - $idle_host end)
            }
        )
        ' \
        "$data_dir/consumer/${exp_num}.json" \
        "$data_dir/${source_dir}/${exp_num}.json" \
        > "$data_dir/validation/${exp_num}.json" || true

        local count
        count=$(jq length "$data_dir/validation/${exp_num}.json" 2>/dev/null || echo "0")
        local reference_mean
        reference_mean=$(jq -r '[.[] | .consumption? | select(. != null)] | if length == 0 then "null" else (add / length) end' "$data_dir/validation/${exp_num}.json" 2>/dev/null || echo "null")
        if [[ "$reference_mean" != "null" ]] && awk -v v="$reference_mean" 'BEGIN { exit !(v <= 0) }'; then
            echo "  WARNING: validation/${exp_num}.json has non-positive workload reference mean (${reference_mean}); MAPE is invalid for this run."
        fi
        echo "  → validation/${exp_num}.json ($count matched records, idle_baseline=$idle_mean)"
    done
}

_diagnose_workload_core_coefficients() {
    local data_dir="${1:-./data}"
    local workload_core_dir="$data_dir/cores/${VALIDATION_WORKLOAD_CPU}"

    [[ -d "$workload_core_dir" ]] || return 0
    [[ -f "$data_dir/timestamps.csv" ]] || return 0

    echo "Checking workload-core coefficients on CPU ${VALIDATION_WORKLOAD_CPU} first..."

    local start_ts=() stress_start_ts=() stress_stop_ts=()
    while IFS=, read -r t_start t_stress_start t_stress_stop _; do
        [[ -n "$t_stress_start" && "$t_stress_start" != "stress_start" ]] || continue
        start_ts+=("$t_start")
        stress_start_ts+=("$t_stress_start")
        stress_stop_ts+=("$t_stress_stop")
    done < "$data_dir/timestamps.csv"

    local n=${#stress_start_ts[@]}
    [[ $n -eq 0 ]] && return 0

    local sorted_exps=()
    local f
    for f in "$workload_core_dir"/*.json; do
        [[ -f "$f" ]] || continue
        local num
        num=$(basename "$f" .json)
        [[ "$num" =~ ^[0-9]+$ ]] && sorted_exps+=("$num")
    done
    IFS=$'\n' sorted_exps=($(sort -n <<<"${sorted_exps[*]}"))
    unset IFS
    [[ ${#sorted_exps[@]} -eq 0 ]] && return 0

    local i
    for i in $(seq 0 $((n - 1))); do
        local exp_num="${sorted_exps[$i]:-}"
        [[ -n "$exp_num" ]] || continue

        local core_file="$workload_core_dir/${exp_num}.json"
        [[ -f "$core_file" ]] || continue

        local idle_coef stress_coef stress_min_coef sibling_stress_coef
        idle_coef=$(jq -r \
            --argjson s "${start_ts[$i]}" \
            --argjson e "${stress_start_ts[$i]}" \
            '[.[] | select(.timestamp >= $s and .timestamp < $e and .coefficient != null) | .coefficient] | if length == 0 then "null" else (add / length) end' \
            "$core_file" 2>/dev/null || echo "null")
        stress_min_coef=$(jq -r \
            --argjson s "${stress_start_ts[$i]}" \
            --argjson e "${stress_stop_ts[$i]}" \
            '[.[] | select(.timestamp >= $s and .timestamp < $e and .coefficient != null) | .coefficient] | if length == 0 then "null" else min end' \
            "$core_file" 2>/dev/null || echo "null")
        stress_coef=$(jq -r \
            --argjson s "${stress_start_ts[$i]}" \
            --argjson e "${stress_stop_ts[$i]}" \
            '[.[] | select(.timestamp >= $s and .timestamp < $e and .coefficient != null) | .coefficient] | if length == 0 then "null" else (add / length) end' \
            "$core_file" 2>/dev/null || echo "null")

        sibling_stress_coef="n/a"
        local sibling_file="$data_dir/cores/${VALIDATION_WORKLOAD_ADJACENT}/${exp_num}.json"
        if [[ -f "$sibling_file" ]]; then
            sibling_stress_coef=$(jq -r \
                --argjson s "${stress_start_ts[$i]}" \
                --argjson e "${stress_stop_ts[$i]}" \
                '[.[] | select(.timestamp >= $s and .timestamp < $e and .coefficient != null) | .coefficient] | if length == 0 then "null" else (add / length) end' \
                "$sibling_file" 2>/dev/null || echo "null")
        fi

        if [[ "$idle_coef" == "null" || "$stress_coef" == "null" || "$stress_min_coef" == "null" ]]; then
            echo "  WARNING: experiment ${exp_num} has insufficient coefficient data for workload CPU ${VALIDATION_WORKLOAD_CPU}."
            continue
        fi

        if awk -v idle="$idle_coef" -v stress="$stress_coef" -v min="$stress_min_coef" 'BEGIN { exit !(idle > 0 && (stress < idle * 0.2 || min < idle * 0.2)) }'; then
            echo "  WARNING: workload CPU ${VALIDATION_WORKLOAD_CPU} coefficient collapsed in experiment ${exp_num}: idle_mean=${idle_coef}, stress_mean=${stress_coef}, stress_min=${stress_min_coef}, sibling_${VALIDATION_WORKLOAD_ADJACENT}_stress_mean=${sibling_stress_coef}"
        else
            echo "  Workload CPU ${VALIDATION_WORKLOAD_CPU} coefficient exp ${exp_num}: idle_mean=${idle_coef}, stress_mean=${stress_coef}, stress_min=${stress_min_coef}, sibling_${VALIDATION_WORKLOAD_ADJACENT}_stress_mean=${sibling_stress_coef}"
        fi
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
            --y-label "Power (µW)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/socket" \
        --metrics core_domain_consumption,core_domain_background \
        --output "$data_dir/consumption_core_domain.png" \
        --y-label "Power (µW)" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    for metric in consumer overhead; do
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/$metric" \
            --metrics consumption \
            --output "$data_dir/consumption_${metric}.png" \
            --y-label "Power (µW)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    for core_dir in "$data_dir/cores/"/*/; do
        [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics consumption \
            --output "$core_dir/consumption.png" \
            --y-label "Power (µW)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    if [[ -d "$data_dir/cores_sum" ]]; then
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/cores_sum" \
            --metrics cores_sum,reference \
            --output "$data_dir/consumption_cores_sum.png" \
            --y-label "Power (µW)" \
            "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    fi

    # Matched consumer-vs-total plot
    local validation_dir="$data_dir/validation"
    if [[ -d "$validation_dir" ]] && ls "$validation_dir"/*.json 2>/dev/null; then
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --metrics consumption \
            --output "$data_dir/consumption_validation.png" \
            --y-label "Power (µW)" \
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
        echo ""
        echo "=== WAPE (Weighted Absolute Percentage Error, via report_error.py) ==="
        venv/bin/python scripts/report_error.py \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --field consumer_consumption \
            --reference consumption \
            --metric wape 2>&1 || true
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
        _extract_validation_consumers "$d" "$tag"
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
echo "  Timings: PRE_STRESS=${VALIDATION_PRE_STRESS}s  OBSERVATION=${VALIDATION_OBSERVATION}s  POLICY_SETTLE=${VALIDATION_POLICY_SETTLE}s"
echo "  Validation policy: stable ondemand/full-range/C-states-enabled; no SMT sibling offlining"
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
    _cleanup_stress_cgroup
    _reduce_noise
    _freeze_cgroups
    _init_dirs

    # Restrict device workqueues to housekeeping CPUs (0,4) to avoid kworker noise
    echo "Removing extra noise from CPUs to system CPUs..."
    scsi_mask=$(cat /sys/bus/workqueue/devices/scsi_tmf_*/cpumask)
    writeback_mask=$(cat /sys/bus/workqueue/devices/writeback/cpumask)
    for wq in /sys/bus/workqueue/devices/scsi_tmf_*/cpumask \
              /sys/bus/workqueue/devices/writeback/cpumask; do
        echo $VALIDATION_MASK | sudo tee "$wq" > /dev/null 2>&1 || true
    done

    _apply_validation_power_policy
    _write_validation_metadata "./data/run_metadata.env"

    timeout=$(_compute_timeout)
    echo "Starting energy measurement tool (timeout=${timeout}s)..."
    if [[ "$tag" = "v1" ]]; then
        echo "Starting unbound scaphandre"
        ./bin/scaphandre -vvvv json -t "${timeout}" \
            --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    else
        taskset -c ${VALIDATION_OBSERVER_CPU} ./bin/scaphandre -vvvv json -t "${timeout}" \
            --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    fi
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

    _extract_validation_consumers "./data" "$tag"
    _diagnose_workload_core_coefficients "./data"

    local_data="validation/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"
    ./cleanup.sh

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _thaw_cgroups
    _cleanup_stress_cgroup
    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in validation/results/${SYSTEM}/${tag}/"
done

# ─── Generate summary report + copy script to data dir ────────────────────
summary_base="validation/data/${SYSTEM}"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Generating summary report..."
./utility/validate-report.py "$summary_base" > "$summary_base/summary"
echo "  → $summary_base/summary"
cp "$0" "$summary_base/validation.sh"
echo "  → $summary_base/validation.sh"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" validation/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./validation.sh plot [extra-args]"
