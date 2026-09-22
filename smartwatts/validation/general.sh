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
#   ./smartwatts/validation/general.sh collect <N> [--system <sys>]
#   ./smartwatts/validation/general.sh all [--no-archive] [--system <sys>] <N> [images...]
#   ./smartwatts/validation/general.sh infer --input <dir> [--system <sys>] [images...]
#   ./smartwatts/validation/general.sh process [--system <sys>] [images...]
#   ./smartwatts/validation/general.sh result [--system <sys>] [images...]
#   ./smartwatts/validation/general.sh summary [--system <sys>] [images...]
#   ./smartwatts/validation/general.sh plot [--system <sys>] [extra-args]
#   ./smartwatts/validation/general.sh <N>     (alias for collect)
#
# collect      capture sensor CSVs only (data/<SYSTEM>/sensor-csv/)
# infer        run the formula (CSV replay) per image against a sensor-CSV dir,
#              writing PowerReports to data/<SYSTEM>/<tag>/
# process      infer + result + summary for each image
# result       compute validation attribution metrics per tag → results/<SYSTEM>/<tag>/
#              (runs inference automatically for any image missing its output)
# summary      ensure inference + results exist (auto-running them when missing),
#              then write results/<SYSTEM>/summary.{csv,md} — an aggregate table
#              across all versions (tags) with results
# all          collect + infer + result + summary; archives previous experiment data
#              (--no-archive prompts before deleting instead)
#
# Tag naming: the output folder tag is the last segment of the image reference
# after splitting on '/' and ':' (vmerv/smartwatts:xgboost → xgboost).
# Without an explicit image list, the script's default INFER_IMAGES array is used.
# --system selects the experiment/<sys>/ data+results tree (default: .env SYSTEM).
#
# Required .env variables:
#   SYSTEM            — hardware identifier, used in output paths
#   WORKLOAD_CPU      — fallback default for SMARTWATTS_VALIDATION_GENERAL_WORKLOAD_CPU
#   IDLE_CPUS         — idle CPU list
#   IRQ_CPU           — IRQ sink CPU
#
# Optional .env variables:
#   SMARTWATTS_VALIDATION_GENERAL_WORKLOAD_CPU   — CPU for the validation stressor (default: WORKLOAD_CPU)
#   SMARTWATTS_VALIDATION_GENERAL_OBSERVER_CPU   — observer CPU (default: TARGET_CPU)
#   SMARTWATTS_VALIDATION_GENERAL_MASK           — workqueue cpumask (default: 11)
#   SMARTWATTS_VALIDATION_GENERAL_PRE_STRESS     — idle before/after stress (default: 60)
#   SMARTWATTS_VALIDATION_GENERAL_OBSERVATION    — stress observation window (default: 60)
#   SMARTWATTS_VALIDATION_GENERAL_POLICY_SETTLE  — settle after power policy (default: 10)
#   ESSENTIAL_CGROUPS                           — cgroups to exclude from freezing
#                             default: init.scope system.slice user.slice stress-ng.slice
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCENARIO_DIR="$SCRIPT_DIR/validation/general"
INFER_CONTAINER_PREFIX="$(basename "$SCENARIO_DIR")"
EXPERIMENT_DIR="$SCENARIO_DIR/experiment"
SYSTEM_DIR="$EXPERIMENT_DIR/${SYSTEM:-}"
DATA_DIR="$SYSTEM_DIR/data"
RESULTS_DIR="$SYSTEM_DIR/results"

source "$TOP_DIR/common.sh"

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

# Formula images used by infer/result/all when none are given on the CLI.
INFER_IMAGES=(
    vmerv/smartwatts:v1
    # vmerv/smartwatts:idle
    # vmerv/smartwatts:linear_global
    # vmerv/smartwatts:linear_global_raw_roc
    # vmerv/smartwatts:linear_no_per_cpu_inference
    # vmerv/smartwatts:linear_raw_roc
    # vmerv/smartwatts:linear_roc
    # vmerv/smartwatts:linear_delta
    # vmerv/smartwatts:per_cpu_inference
    # vmerv/smartwatts:random_forest
    # vmerv/smartwatts:random_forest_global
    # vmerv/smartwatts:random_forest_global_raw_roc
    # vmerv/smartwatts:random_forest_no_per_cpu_inference
    # vmerv/smartwatts:random_forest_raw_roc
    # vmerv/smartwatts:random_forest_roc
    # vmerv/smartwatts:random_forest_delta
    # vmerv/smartwatts:xgboost
    # vmerv/smartwatts:xgboost_global
    # vmerv/smartwatts:xgboost_global_raw_roc
    # vmerv/smartwatts:xgboost_no_per_cpu_inference
    # vmerv/smartwatts:xgboost_raw_roc
    # vmerv/smartwatts:xgboost_roc
    # vmerv/smartwatts:xgboost_delta
    # vmerv/smartwatts:ensemble
    # vmerv/smartwatts:ensemble_raw
)
_CLEANED=0

# ─── SmartWatts lifecycle ────────────────────────────────────────────────────

_start_smartwatts() {
    local compose="$SCENARIO_DIR/docker-compose-${SYSTEM}.yaml"
    [[ -f "$compose" ]] || {
        echo "ERROR: $compose not found."
        exit 1
    }
    echo "Starting SmartWatts sensor stack ($compose)..."
    export SYSTEM
    docker compose -f "$compose" down 2>/dev/null || true
    docker compose -f "$compose" up -d
    echo "Waiting for SmartWatts to initialize (20s)..."
    sleep 20
}

_stop_smartwatts() {
    echo "Stopping SmartWatts stack (docker-compose-${SYSTEM}..."
    docker compose -f "$SCENARIO_DIR/docker-compose-${SYSTEM}.yaml" down || true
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
    local n=$1
    local per_experiment=$(( VALIDATION_PRE_STRESS + VALIDATION_OBSERVATION + VALIDATION_PRE_STRESS ))
    echo $(( n * per_experiment / 60 ))
}

_init_dirs() {
    mkdir -p "$DATA_DIR/sensor-csv"
    echo "Changing data dir permissions..."
    chmod 777 "$DATA_DIR" "$DATA_DIR/sensor-csv"
    echo "Cleaning timestamp files and extracted data..."
    rm -f "$DATA_DIR/sensor-csv"/*.csv
    > "$DATA_DIR/timestamps.csv"
    rm -rf ./extracted || true
    mkdir -p ./extracted
}

_wait_for_sensor_csv() {
    local timeout=60 waited=0
    echo "Waiting for sensor CSV output (rapl.csv)..."
    while [[ ! -f "$DATA_DIR/sensor-csv/rapl.csv" ]]; do
        (( waited += 5 ))
        if (( waited >= timeout )); then
            echo "ERROR: sensor did not produce rapl.csv within ${timeout}s. Aborting."
            return 1
        fi
        sleep 5
    done
    echo "  Sensor CSVs present after ${waited}s."
}

_cleanup() {
    (( _CLEANED )) && return 0
    _CLEANED=1
    echo "Cleaning up..."
    _stop_smartwatts || true
    _thaw_cgroups || true
    _cleanup_stress_cgroup || true
    _restore_noise || true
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
    local out="${1:-$DATA_DIR/run_metadata.env}"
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
    local stressor="$SCRIPT_DIR/stress-ng"
    [[ -x "$stressor" ]] || stressor="$TOP_DIR/stress-ng"
    taskset -c 0 \
        "$stressor" \
        -c 1 -t "$(( VALIDATION_OBSERVATION + 2 ))s" --taskset "${VALIDATION_WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_ppid=$!

    echo "Wait Started..."
    sleep "${VALIDATION_OBSERVATION}"
    echo "Wait Done..."

    # The stressor self-terminates (-t OBSERVATION+2); the wrapper is reaped
    # once the workload window elapses. No PID lookup is needed.
    _wait_stressor_wrapper "$stress_ppid" "$(( VALIDATION_OBSERVATION + 2 + 15 ))" || true
    local TS_STRESS_STOP
    TS_STRESS_STOP=$(date +%s)

    echo "  [3] Idle recovery (${VALIDATION_PRE_STRESS}s)..."
    sleep "${VALIDATION_PRE_STRESS}"
    local TS_END
    TS_END=$(date +%s)

    echo "${TS_START},${TS_STRESS_START},${TS_STRESS_STOP},${TS_END}" >> "$DATA_DIR/timestamps.csv"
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
    local data_dir="${1:-$DATA_DIR}"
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
    local data_dir="$DATA_DIR/$tag"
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

_curate_graphs() {
    local tag=$1
    local src="$DATA_DIR/$tag"
    local dst="$RESULTS_DIR/$tag"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_consumer.png consumption_rapl.png consumption_validation.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="$DATA_DIR/$tag"
    local results_dir="$RESULTS_DIR/$tag"
    local validation_dir="$data_dir/validation"
    [[ -d "$validation_dir" ]] || return 0
    mkdir -p "$results_dir"

    echo "  Computing validation attribution metrics..."
    {
        echo "=== MAPE (consumer_consumption vs consumption, via report_error.py) ==="
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/report_error.py" \
            --data-dir "$data_dir" \
            --input-dir "$validation_dir" \
            --field consumer_consumption \
            --reference consumption \
            --metric mape  || true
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

# ─── CLI / dispatch ───────────────────────────────────────────────────────────

PYTHON="$TOP_DIR/venv/bin/python"
[[ -x "$PYTHON" ]] || PYTHON=python3

ORIG_PWD="$(pwd)"
cd "$TOP_DIR"
_load_env

TARGET_SYSTEM="$SYSTEM"
NO_ARCHIVE=0
_REST=()
_FLAG_INPUT=""

# Recompute system-nested paths from TARGET_SYSTEM.
_system_dirs() {
    SYSTEM_DIR="$EXPERIMENT_DIR/$TARGET_SYSTEM"
    DATA_DIR="$SYSTEM_DIR/data"
    RESULTS_DIR="$SYSTEM_DIR/results"
}

_parse_flags() {
    _REST=()
    _FLAG_INPUT=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --system)
                [[ $# -ge 2 ]] || { echo "ERROR: --system needs a value"; return 1; }
                TARGET_SYSTEM="$2"; shift 2 ;;
            --no-archive)
                NO_ARCHIVE=1; shift ;;
            --input)
                [[ $# -ge 2 ]] || { echo "ERROR: --input needs a value"; return 1; }
                _FLAG_INPUT="$2"; shift 2 ;;
            *)
                _REST+=("$1"); shift ;;
        esac
    done
    _system_dirs
}

# ─── Collection ───────────────────────────────────────────────────────────────

_run_collection() {
    local n=$1
    _system_dirs
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 )) || { echo "ERROR: N must be an integer >= 1."; return 1; }
    [[ "$TARGET_SYSTEM" == "$SYSTEM" ]] || {
        echo "ERROR: collect runs on the current system ($SYSTEM); --system must equal SYSTEM."
        return 1
    }

    echo "Preparing experiment dirs..."
    if (( NO_ARCHIVE )); then
        echo "  --no-archive: existing $DATA_DIR and $RESULTS_DIR will be removed."
        read -r -p "  Continue and delete them? [y/N] " _ans
        [[ "$_ans" =~ ^[Yy]$ ]] || { echo "Aborted."; return 1; }
        rm -rf "$DATA_DIR" "$RESULTS_DIR"
    else
        echo "Archiving existing data and results..."
        _archive_all_existing "$EXPERIMENT_DIR"
    fi

    _check_governor
    _check_isolcpus "$VALIDATION_WORKLOAD_CPU"

    local ESTIMATED
    ESTIMATED=$(_estimate_minutes "$n")
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  SmartWatts Validation — ${n} experiment(s)"
    printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
    echo "  System: ${SYSTEM}  |  Workload CPU: ${VALIDATION_WORKLOAD_CPU}  |  Workload Adjacent: ${VALIDATION_WORKLOAD_ADJACENT}"
    echo "  Timings: PRE_STRESS=${VALIDATION_PRE_STRESS}s  OBSERVATION=${VALIDATION_OBSERVATION}s  POLICY_SETTLE=${VALIDATION_POLICY_SETTLE}s"
    echo "  Validation policy: stable ondemand/full-range/C-states-enabled; no SMT sibling offlining"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    sleep 3

    sudo -v
    trap _cleanup EXIT

    _cleanup_stress_cgroup
    _reduce_noise
    _freeze_cgroups
    _init_dirs

    echo "Removing extra noise from CPUs to system CPUs..."
    for wq in /sys/bus/workqueue/devices/scsi_tmf_*/cpumask \
              /sys/bus/workqueue/devices/writeback/cpumask; do
        echo "$VALIDATION_MASK" | sudo tee "$wq" > /dev/null || true
    done

    _apply_validation_power_policy
    _write_validation_metadata "$DATA_DIR/run_metadata.env"

    _start_smartwatts
    _wait_for_sensor_csv

    echo "start,stress_start,stress_stop,end" > "$DATA_DIR/timestamps.csv"
    for i in $(seq 1 "$n"); do
        _run_experiment "$i"
    done

    _stop_smartwatts

    mkdir -p "$DATA_DIR"

    _thaw_cgroups
    _cleanup_stress_cgroup
    _restore_noise
    _CLEANED=1

    [[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
        chown -R "${OWNER_USER}:${OWNER_GROUP}" "$SCENARIO_DIR/"

    echo ""
    echo "Done. Sensor CSVs in $DATA_DIR/sensor-csv"
    echo "Run offline inference + metrics:  $0 all [images...]  or  $0 infer [images...]"
}

# ─── Offline commands ────────────────────────────────────────────────────────

# Per-tag result hook used by _result_many (common.sh).
_scenario_result() {
    local tag=$1 out_dir=$2 res_dir=$3
    local ts_csv="$out_dir/timestamps.csv"
    [[ -f "$ts_csv" ]] || { echo "ERROR: $ts_csv not found (infer output lacks timestamps)"; return 1; }

    echo "=== Extracting from inferred PowerReports ($out_dir) ==="
    mkdir -p "$out_dir/extracted"
    SMARTWATTS_DATA_DIR="$out_dir" \
    TIMESTAMPS_CSV="$ts_csv" \
    OUTPUT_DIR="$out_dir/extracted" \
        "$SCRIPT_DIR/extract.sh"

    _extract_validation_consumers "$out_dir" "$out_dir/extracted"

    local validation_dir="$out_dir/validation"
    mkdir -p "$res_dir"
    if [[ -d "$validation_dir" ]] && ls "$validation_dir"/*.json >/dev/null 2>&1; then
        echo "=== Computing validation attribution metrics ==="
        {
            echo "=== MAPE (consumer_consumption vs consumption, via report_error.py) ==="
            "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
                --data-dir "$out_dir" \
                --input-dir "$validation_dir" \
                --field consumer_consumption \
                --reference consumption \
                --metric mape  || true
            echo ""
            echo "=== WAPE (Weighted Absolute Percentage Error, via report_error.py) ==="
            "$PYTHON" "$TOP_DIR/scripts/report_error.py" \
                --data-dir "$out_dir" \
                --input-dir "$validation_dir" \
                --field consumer_consumption \
                --reference consumption \
                --metric wape  || true
        } > "$res_dir/metrics"
        echo "  → Metrics saved to $res_dir/metrics"
    fi

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
}

# infer --input <dir> [--system <sys>] [images...]
# Runs the formula (CSV replay) per image against a captured sensor-CSV folder.
_infer_cmd() {
    _parse_flags "$@" || return 1
    local images=("${_REST[@]}")
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    local input="${_FLAG_INPUT:-$DATA_DIR/sensor-csv}"
    [[ "$input" == /* ]] || input="$ORIG_PWD/$input"
    _infer_many "$input" "$DATA_DIR" "$SCENARIO_DIR" "${images[@]}"
}

# result [--system <sys>] [images...]
# Computes validation attribution metrics per tag.
_result_cmd() {
    _parse_flags "$@" || return 1
    local images=("${_REST[@]}")
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    if [[ ! -d "$DATA_DIR/sensor-csv" ]] || [[ ! -f "$DATA_DIR/timestamps.csv" ]]; then
        echo "ERROR: no experiment data found at $DATA_DIR (missing sensor-csv/ or timestamps.csv)."
        echo "  Run  $0 collect <N>  first."
        return 1
    fi
    _result_many_auto "$DATA_DIR/sensor-csv" "$DATA_DIR" "$RESULTS_DIR" "$SCENARIO_DIR" "${images[@]}"
}

# summary [--system <sys>] [images...]
# Ensures inference + results exist (auto-running infer/result when missing),
# then writes results/<SYSTEM>/summary.csv + summary.md across all versions.
_summary_cmd() {
    _parse_flags "$@" || return 1
    local images=("${_REST[@]}")
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    if [[ ! -d "$DATA_DIR/sensor-csv" ]] || [[ ! -f "$DATA_DIR/timestamps.csv" ]]; then
        echo "ERROR: no experiment data found at $DATA_DIR (missing sensor-csv/ or timestamps.csv)."
        echo "  Run  $0 collect <N>  first."
        return 1
    fi
    local rc=0
    _summary_many "$DATA_DIR/sensor-csv" "$DATA_DIR" "$RESULTS_DIR" "$SCENARIO_DIR" "${images[@]}" || rc=1
    "$PYTHON" "$SCRIPT_DIR/validation/summary.py" \
        --scenario general \
        --results-dir "$RESULTS_DIR" || rc=1
    echo "  → Summary saved to $RESULTS_DIR/summary.csv and $RESULTS_DIR/summary.md"
    return $rc
}

# plot [--system <sys>] [images...] — regenerate plots + metrics from saved data.
_plot_cmd() {
    _parse_flags "$@" || return 1
    local plot_args=()
    for _a in "${_REST[@]}"; do
        case "$_a" in
            -*) plot_args+=("$_a") ;;
            *) ;;
        esac
    done
    local images=()
    for _a in "${_REST[@]}"; do
        case "$_a" in
            -*) ;;
            *) images+=("$_a") ;;
        esac
    done
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    local tag out_dir rc=0
    for img in "${images[@]}"; do
        tag=$(_image_tag "$img")
        out_dir="$DATA_DIR/$tag"
        if [[ ! -d "$out_dir" ]]; then
            echo "  No inference output for tag '$tag' at $out_dir, skipping."
            continue
        fi
        echo "=== Plotting tag '$tag' ==="
        _run_tag_plots "$tag" "${plot_args[@]}"
        _curate_graphs "$tag"
        _report_metrics "$tag" || true
    done
    return $rc
}

# all [--no-archive] [--system <sys>] <N> [images...]
_all_cmd() {
    _parse_flags "$@" || return 1
    [[ ${#_REST[@]} -ge 1 ]] || { echo "ERROR: all needs <N> [images...]"; return 1; }
    local n="${_REST[0]}"
    local images=("${_REST[@]:1}")
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    _run_collection "$n" || return 1
    local rc=0
    _infer_cmd "${images[@]}" || rc=1
    _result_cmd "${images[@]}" || rc=1
    _summary_cmd "${images[@]}" || rc=1
    return $rc
}

# ─── Dispatch ────────────────────────────────────────────────────────────────

trap 'echo "Interrupted — cleaning up infer containers"; _cleanup_infer' INT TERM

CMD="${1:-}"
case "$CMD" in
    infer)
        shift; _infer_cmd "$@"; exit $? ;;
    process)
        shift; _infer_cmd "$@"; _result_cmd "$@"; _summary_cmd "$@"; exit $? ;;
    summary)
        shift; _summary_cmd "$@"; exit $? ;;
    result)
        shift; _result_cmd "$@"; exit $? ;;
    plot)
        shift; _plot_cmd "$@"; exit $? ;;
    collect)
        shift; _parse_flags "$@" || exit 1
        [[ ${#_REST[@]} -eq 1 ]] || { echo "Usage: $0 collect <N> [--system <sys>]"; exit 1; }
        _run_collection "${_REST[0]}" ;;
    all)
        shift; _all_cmd "$@" ;;
    *)
        if [[ "$CMD" =~ ^[0-9]+$ ]]; then
            _run_collection "$CMD"
        else
            echo "Usage: $0 {collect|all|infer|process|result|summary|plot} ...   or   $0 <N>"
            echo "  See the header comment for the full CLI."
            exit 1
        fi
        ;;
esac
