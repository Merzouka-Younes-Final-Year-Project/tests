#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# general.sh — SmartWatts attribution validation (METRION-inspired)
#
# Measures SmartWatts' per-process power attribution accuracy by comparing
# per-cgroup attributed consumption to total RAPL package power during a
# controlled workload. Non-essential cgroups are frozen to reduce noise.
#
# Usage:
#   ./smartwatts/validation/general.sh <N>          Run N experiments per tag
#   ./smartwatts/validation/general.sh plot [ARGS]  Re-generate + curate plots only
#   ./smartwatts/validation/general.sh extract      Re-run validation extraction on saved data
#   ./smartwatts/validation/general.sh infer --input <dir> [--output <dir>]
#                   Run the formula (inference) on a captured sensor-CSV folder
#                   <dir>, writing PowerReports to --output (default: formula-output)
#   ./smartwatts/validation/general.sh result --output-dir <dir>
#                   Compute validation metrics on inferred PowerReports
#                   (default: formula-output)
#
# Required .env variables:
#   SYSTEM            — hardware identifier, used in output paths
#   WORKLOAD_CPU      — fallback default for SMARTWATTS_VALIDATION_GENERAL_WORKLOAD_CPU
#   IDLE_CPUS         — idle CPU list
#   IRQ_CPU           — IRQ sink CPU
#
# Optional .env variables:
#   SMARTWATTS_VALIDATION_FORMULA_IMAGE          — shared formula image for inference
#   SMARTWATTS_VALIDATION_GENERAL_WORKLOAD_CPU   — CPU for the validation stressor (default: WORKLOAD_CPU)
#   SMARTWATTS_VALIDATION_GENERAL_OBSERVER_CPU   — observer CPU (default: TARGET_CPU)
#   SMARTWATTS_VALIDATION_GENERAL_MASK           — workqueue cpumask (default: 11)
#   SMARTWATTS_VALIDATION_GENERAL_PRE_STRESS     — idle before/after stress (default: 60)
#   SMARTWATTS_VALIDATION_GENERAL_OBSERVATION    — stress observation window (default: 60)
#   SMARTWATTS_VALIDATION_GENERAL_POLICY_SETTLE  — settle after power policy (default: 10)
#   ESSENTIAL_CGROUPS                           — cgroups to exclude from freezing
#                             default: init.scope system.slice user.slice
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCENARIO_DIR="$SCRIPT_DIR/validation/general"
EXPERIMENT_DIR="$SCENARIO_DIR/experiment"
DATA_DIR="$EXPERIMENT_DIR/data"
RESULTS_DIR="$EXPERIMENT_DIR/results"

source "$TOP_DIR/common.sh"

# ── Validation-specific defaults ─────────────────────────────────────────────
IMAGE="${SMARTWATTS_VALIDATION_GENERAL_IMAGE:-${SMARTWATTS_VALIDATION_FORMULA_IMAGE:-powerapi/smartwatts-formula}}"
VALIDATION_PRE_STRESS=60
VALIDATION_OBSERVATION=60
VALIDATION_POLICY_SETTLE=10

ESSENTIAL_CGROUPS=(
    init.scope
    system.slice
    user.slice
)

TAGS=(
    smartwatts
)

# ─── SmartWatts lifecycle ────────────────────────────────────────────────────

_start_smartwatts() {
    echo "Starting SmartWatts stack (docker-compose-${SYSTEM}.yaml)..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" up -d
    echo "Waiting for SmartWatts to initialize (20s)..."
    sleep 20
}

_stop_smartwatts() {
    echo "Stopping SmartWatts stack (docker-compose-${SYSTEM}..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" down || true
}

_clean_smartwatts_data() {
    echo "Cleaning SmartWatts sensor data..."
    rm -rf ./data/sensor-* 2>/dev/null || true
}

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="$TOP_DIR/.env"
    [[ -f "$env_file" ]] || {
        echo "ERROR: .env not found in $TOP_DIR."
        echo "  Copy .env.example to .env and configure for this system."
        exit 1
    }
    source "$env_file"

    for var in SYSTEM WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done

    _parse_idle_cpus
    _compute_masks

    VALIDATION_WORKLOAD_CPU="${SMARTWATTS_VALIDATION_GENERAL_WORKLOAD_CPU:-$WORKLOAD_CPU}"
    VALIDATION_OBSERVER_CPU="${SMARTWATTS_VALIDATION_GENERAL_OBSERVER_CPU:-$TARGET_CPU}"
    VALIDATION_MASK="${SMARTWATTS_VALIDATION_GENERAL_MASK:-11}"
    [[ "$VALIDATION_WORKLOAD_CPU" =~ ^[0-9]+$ ]] || {
        echo "ERROR: SMARTWATTS_VALIDATION_GENERAL_WORKLOAD_CPU must be a single integer"; exit 1;
    }
    _read_hw_freq "$VALIDATION_WORKLOAD_CPU"

    # Auto-detect SMT sibling of the validation stressor CPU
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

    VALIDATION_PRE_STRESS="${SMARTWATTS_VALIDATION_GENERAL_PRE_STRESS:-60}"
    VALIDATION_OBSERVATION="${SMARTWATTS_VALIDATION_GENERAL_OBSERVATION:-60}"
    VALIDATION_POLICY_SETTLE="${SMARTWATTS_VALIDATION_GENERAL_POLICY_SETTLE:-10}"
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    local per_experiment=$(( VALIDATION_PRE_STRESS + VALIDATION_OBSERVATION + VALIDATION_PRE_STRESS ))
    local per_tag=$(( n * per_experiment ))
    echo $(( num_tags * per_tag / 60 ))
}

_init_dirs() {
    mkdir -p ./data
    echo "Changing data dir permissions..."
    chmod 777 ./data
    echo "Cleaning timestamp files and extracted data..."
    > ./data/timestamps.csv
    > ./data/tmp_pid.txt
    rm -rf ./extracted ./data/validation  || true
    mkdir -p ./extracted
}

# ── Power policy ───────────────────────────────────────────────────────────────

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
    cpupower -c ${VALIDATION_WORKLOAD_CPU} idle-set --enable-all  || true
    echo "  Settling ${VALIDATION_POLICY_SETTLE}s before SmartWatts starts..."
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
    echo "Retreiving PID..."
    _record_stressor_pid "tmp_pid" "${VALIDATION_WORKLOAD_CPU}"
    local stress_pid
    echo "Retreived PID..."
    stress_pid=$(tail -1 "./data/tmp_pid.txt")

    echo "Wait Started..."
    sleep "${VALIDATION_OBSERVATION}"
    echo "Wait Done..."

    kill "$stress_pid" "$stress_ppid" 2>/dev/null || true
    wait "$stress_pid" 2>/dev/null || true
    wait "$stress_ppid" 2>/dev/null || true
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

_robust_field_mean() {
    local json_file=$1
    local field=$2
    local start_ts=$3
    local stop_ts=$4

    python3 -c '
import json, sys
sys.path.insert(0, "'"$TOP_DIR"'/scripts")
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

_extract_validation_consumers() {
    local data_dir="${1:-./data}"
    local extracted_dir="${2:-./extracted}"

    echo "Extracting validation consumer-to-power matches..."

    mkdir -p "$data_dir/validation/old"
    if ls "$data_dir/validation"/*.json &>/dev/null ; then
        mv "$data_dir/validation"/*.json "$data_dir/validation/old/"  || true
    fi

    # Reference: RAPL package power (host extraction)
    local total_field="consumption"
    echo "  Reference: RAPL package power (host/${total_field})"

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

    # Get sorted experiment numbers from consumer output
    local sorted_exps=()
    for f in "$extracted_dir/consumer"/*.json; do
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

        [[ -f "$extracted_dir/consumer/${exp_num}.json" ]] || continue
        [[ -f "$extracted_dir/host/${exp_num}.json" ]] || continue

        # Compute idle baseline from RAPL host reference
        local idle_mean
        idle_mean=$(_robust_field_mean "$extracted_dir/host/${exp_num}.json" "$total_field" "$t_start" "$s_start")

        # Join consumer and host records by timestamp within [stress_start, stress_stop),
        # subtract idle baseline from host consumption to get workload-only power delta
        jq -s \
            --argjson s "$s_start" \
            --argjson e "$s_stop" \
            --argjson idle "$idle_mean" \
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
                consumer_consumption: (map(.consumption) | add / length),
                consumption: (($r[$total] // 0) - $idle)
            }
        )
        ' \
        "$extracted_dir/consumer/${exp_num}.json" \
        "$extracted_dir/host/${exp_num}.json" \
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

# ── Plotting ───────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="$DATA_DIR/${SYSTEM}/${tag}"
    [[ -d "$data_dir" ]] || { echo "  No data for $tag, skipping plots."; return; }
    echo "  Plotting $tag..."

    local extracted="$data_dir/extracted"
    if [[ -d "$extracted/host" ]]; then
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/host" \
            --metrics consumption \
            --output "$data_dir/consumption_host.png" \
            --y-label "Power (W)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
    if [[ -d "$extracted/consumer" ]]; then
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/consumer" \
            --metrics consumption \
            --output "$data_dir/consumption_consumer.png" \
            --y-label "Power (W)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
    if [[ -d "$extracted/rapl" ]]; then
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/rapl" \
            --metrics power_w \
            --output "$data_dir/consumption_rapl.png" \
            --y-label "Power (W)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi

    # Matched consumer-vs-total plot
    local validation_dir="$data_dir/validation"
    if [[ -d "$validation_dir" ]] && ls "$validation_dir"/*.json ; then
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --metrics consumption \
            --output "$data_dir/consumption_validation.png" \
            --y-label "Power (W)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
}

# ── Re-extraction ─────────────────────────────────────────────────────────────

_run_tag_extract() {
    local tag=$1
    local data_dir="$DATA_DIR/${SYSTEM}/${tag}"
    [[ -d "$data_dir" ]] || { echo "  No data for $tag, skipping extraction."; return; }
    echo "  Extracting validation data for $tag..."
    _extract_validation_consumers "$data_dir" "$data_dir/extracted"
}

_curate_graphs() {
    local tag=$1
    local src="$DATA_DIR/${SYSTEM}/${tag}"
    local dst="$RESULTS_DIR/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_consumer.png consumption_rapl.png consumption_validation.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="$DATA_DIR/${SYSTEM}/${tag}"
    local results_dir="$RESULTS_DIR/${SYSTEM}/${tag}"
    local validation_dir="$data_dir/validation"
    [[ -d "$validation_dir" ]] || return 0
    mkdir -p "$results_dir"

    echo "  Computing validation attribution metrics..."
    {
        echo "=== Attribution ratio (consumer_consumption / consumption, via report_overhead.py) ==="
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/report_overhead.py" \
            --no-timestamps \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --field consumer_consumption \
            --total-field consumption \
            --metrics percentage  || true
        echo ""
        echo "=== Relative error ((consumption - consumer_consumption) / consumption * 100, + MAPE, via report_error.py) ==="
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/report_error.py" \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --field consumer_consumption \
            --reference consumption \
            --metric relative_error  || true
        echo ""
        echo "=== WAPE (Weighted Absolute Percentage Error, via report_error.py) ==="
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/report_error.py" \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --field consumer_consumption \
            --reference consumption \
            --metric wape  || true
    } > "$results_dir/metrics"
    echo "  → Metrics saved to $results_dir/metrics"
}

# ─── Inference & results (offline) ───────────────────────────────────────────

PYTHON="$TOP_DIR/venv/bin/python"
[[ -x "$PYTHON" ]] || PYTHON=python3

# infer --input <dir> [--output <dir> default formula-output]
# Runs the formula (CSV replay) over a captured sensor-CSV folder.
_infer_cmd() {
    local input="" output="formula-output" config

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --input)  [[ $# -ge 2 ]] || { echo "ERROR: --input needs a value"; return 1; }; input="$2"; shift 2;;
            --output) [[ $# -ge 2 ]] || { echo "ERROR: --output needs a value"; return 1; }; output="$2"; shift 2;;
            *) echo "Unknown option: $1"; echo "Usage: $0 infer --input <dir> [--output <dir>]"; return 1;;
        esac
    done
    [[ -n "$input" ]] || { echo "ERROR: --input is required"; return 1; }

    config="$SCENARIO_DIR/config_smartwatts_csv_${SYSTEM}.json"
    [[ -f "$config" ]] || config="$SCENARIO_DIR/config_smartwatts_csv.json"
    [[ -f "$config" ]] || { echo "ERROR: no CSV formula config in $SCENARIO_DIR"; return 1; }

    _run_formula_replay "$input" "$output" "$config" "$IMAGE"

    # Co-locate run metadata so `result` is self-contained on one folder.
    for meta in timestamps.csv manifest.csv tmp_pid.txt run_metadata.env config_smartwatts_csv.json; do
        [[ -f "$input/$meta" ]] && cp "$input/$meta" "$output/$meta" 2>/dev/null || true
    done
    echo "  Inference done. Run  $0 result --output-dir \"$output\"  to compute metrics."
}

# result [--output-dir <dir> default formula-output]
# Computes validation attribution metrics over inferred PowerReports.
_result_cmd() {
    local output_dir="formula-output" work validation_dir ts_csv

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --output-dir) [[ $# -ge 2 ]] || { echo "ERROR: --output-dir needs a value"; return 1; }; output_dir="$2"; shift 2;;
            *) echo "Unknown option: $1"; echo "Usage: $0 result [--output-dir <dir>]"; return 1;;
        esac
    done
    [[ -d "$output_dir" ]] || { echo "ERROR: output dir not found: $output_dir"; return 1; }
    ts_csv="$output_dir/timestamps.csv"
    [[ -f "$ts_csv" ]] || { echo "ERROR: $ts_csv not found (infer output lacks timestamps)"; return 1; }

    work=$(mktemp -d)
    trap "rm -rf '$work'" EXIT
    cp "$ts_csv" "$work/timestamps.csv"

    echo "=== Extracting from inferred PowerReports ($output_dir) ==="
    SMARTWATTS_DATA_DIR="$output_dir" \
    TIMESTAMPS_CSV="$ts_csv" \
    OUTPUT_DIR="$work/extracted" \
        "$SCRIPT_DIR/extract.sh"

    _extract_validation_consumers "$work" "$work/extracted"

    validation_dir="$work/validation"
    if [[ -d "$validation_dir" ]] && ls "$validation_dir"/*.json >/dev/null 2>&1; then
        echo "=== Computing validation attribution metrics ==="
        {
            echo "=== Attribution ratio (consumer_consumption / consumption, via report_overhead.py) ==="
            "$PYTHON" "$TOP_DIR/scripts/report_overhead.py" \
                --no-timestamps \
                --data-dir "$work" \
                --input-dir "$validation_dir" \
                --field consumer_consumption \
                --total-field consumption \
                --metrics percentage || true
            echo ""
            echo "=== Relative error ((consumption - consumer_consumption) / consumption * 100, + MAPE, via report_error.py) ==="
            "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
                --data-dir "$work" \
                --input-dir "$validation_dir" \
                --field consumer_consumption \
                --reference consumption \
                --metric relative_error || true
            echo ""
            echo "=== WAPE (Weighted Absolute Percentage Error, via report_error.py) ==="
            "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
                --data-dir "$work" \
                --input-dir "$validation_dir" \
                --field consumer_consumption \
                --reference consumption \
                --metric wape || true
        } | tee "$output_dir/metrics"
        echo "  → Metrics saved to $output_dir/metrics"
    fi
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "infer" ]]; then
    shift
    _infer_cmd "$@"
    exit 0
fi

if [[ "${1:-}" == "result" ]]; then
    shift
    _result_cmd "$@"
    exit 0
fi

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
        _run_tag_extract "$tag"
    done
    exit 0
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 <N>  or  $0 plot [plot-args]  or  $0 extract"
    exit 1
fi

echo "Archiving existing data and results..."
_archive_all_existing "$EXPERIMENT_DIR"

_check_governor
_check_isolcpus "$VALIDATION_WORKLOAD_CPU"

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  SmartWatts Validation — ${N} experiment(s) per tag, ${#TAGS[@]} tags"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload CPU: ${VALIDATION_WORKLOAD_CPU}  |  Workload Adjacent: ${VALIDATION_WORKLOAD_ADJACENT}"
echo "  Timings: PRE_STRESS=${VALIDATION_PRE_STRESS}s  OBSERVATION=${VALIDATION_OBSERVATION}s  POLICY_SETTLE=${VALIDATION_POLICY_SETTLE}s"
echo "  Validation policy: stable ondemand/full-range/C-states-enabled; no SMT sibling offlining"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

for tag in "${TAGS[@]}"; do
    echo "════════════════════════════════════════════════════"
    echo "  TAG: $tag"
    echo "════════════════════════════════════════════════════"

    sudo -v
    _reduce_noise
    _freeze_cgroups
    _init_dirs

    # Restrict device workqueues to housekeeping CPUs to avoid kworker noise
    echo "Removing extra noise from CPUs to system CPUs..."
    for wq in /sys/bus/workqueue/devices/scsi_tmf_*/cpumask \
              /sys/bus/workqueue/devices/writeback/cpumask; do
        echo $VALIDATION_MASK | sudo tee "$wq" > /dev/null  || true
    done

    _apply_validation_power_policy
    _write_validation_metadata "./data/run_metadata.env"

    _clean_smartwatts_data
    _start_smartwatts

    pwd
    echo "start,stress_start,stress_stop,end" > ./data/timestamps.csv

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    _stop_smartwatts

    echo "Extracting SmartWatts data..."
    "$SCRIPT_DIR/extract.sh"

    _extract_validation_consumers "./data" "./extracted"

    local_data="$DATA_DIR/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"
    if [[ -d ./extracted ]]; then
        cp -r ./extracted "$local_data/extracted"
        rm -rf ./extracted
    fi
    "$TOP_DIR/cleanup.sh"

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _thaw_cgroups
    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in $RESULTS_DIR/${SYSTEM}/${tag}/"
done

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" "$SCENARIO_DIR/"

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./smartwatts/validation/general.sh plot [extra-args]"
