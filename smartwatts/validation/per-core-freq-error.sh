#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# per-core-freq-error.sh — SmartWatts accuracy vs average-frequency model
#
# Demonstrates that SmartWatts can be inaccurate because it uses the average
# frequency over all cores rather than the frequency of each core. Each
# experiment runs the same workload on WORKLOAD_CPU twice:
#
#   phase 1 (all-min):       every core is set to the LOWEST available
#                            frequency step (from `cpupower frequency-info`)
#   phase 2 (max-except-wl): every core is set to the HIGHEST available step,
#                            except the workload core AND its SMT sibling (both
#                            threads of a physical core share one clock, so the
#                            sibling must stay low too), which stay at the
#                            lowest (so the model sees a high average frequency)
#
# The final metric is how much the inferred power of the workload changed
# between the two phases: mean(phase2) - mean(phase1) and that difference as a
# percentage of mean(phase1). Because each phase launches its own stress-ng
# container, each phase's cgroup scope identifies a PowerReport.csv covering
# only that phase's execution (the consumer only counts while the workload
# runs). Per experiment the means of phase 1 and 2 are reported.
#
# Usage:
#   ./smartwatts/validation/per-core-freq-error.sh collect <N> [--system <sys>]
#   ./smartwatts/validation/per-core-freq-error.sh all [--no-archive] [--system <sys>] <N> [images...]
#   ./smartwatts/validation/per-core-freq-error.sh infer --input <dir> [--system <sys>] [images...]
#   ./smartwatts/validation/per-core-freq-error.sh process [--system <sys>] [images...]
#   ./smartwatts/validation/per-core-freq-error.sh result [--system <sys>] [images...]
#   ./smartwatts/validation/per-core-freq-error.sh summary [--system <sys>] [images...]
#   ./smartwatts/validation/per-core-freq-error.sh plot [--system <sys>] [extra-args]
#   ./smartwatts/validation/per-core-freq-error.sh <N>     (alias for collect)
#
# collect      capture sensor CSVs only (data/<SYSTEM>/sensor-csv/)
# infer        run the formula (CSV replay) per image against a sensor-CSV dir,
#              writing PowerReports to data/<SYSTEM>/<tag>/
# process      infer + result + summary for each image
# result       compute per-phase frequency-error metrics per tag → results/<SYSTEM>/<tag>/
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
#   SYSTEM       — hardware identifier (docker-compose-${SYSTEM}.yaml)
#   WORKLOAD_CPU — CPU running the workload
#   IDLE_CPUS    — idle CPU list
#   IRQ_CPU      — IRQ sink CPU
#
# Optional .env variables:
#   SMARTWATTS_VALIDATION_PER_CORE_FREQ_SETTLE     — workload run per phase (s, default 60)
#   SMARTWATTS_VALIDATION_PER_CORE_FREQ_PRE_WAIT   — wait before each phase (s, default 30)
#   SMARTWATTS_VALIDATION_PER_CORE_FREQ_POST_WAIT  — wait after each phase (s, default 30)
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCENARIO_DIR="$SCRIPT_DIR/validation/per-core-freq-error"
INFER_CONTAINER_PREFIX="$(basename "$SCENARIO_DIR")"
EXPERIMENT_DIR="$SCENARIO_DIR/experiment"
SYSTEM_DIR="$EXPERIMENT_DIR/${SYSTEM:-}"
DATA_DIR="$SYSTEM_DIR/data"
RESULTS_DIR="$SYSTEM_DIR/results"

source "$TOP_DIR/common.sh"

PYTHON="$TOP_DIR/venv/bin/python"
[[ -x "$PYTHON" ]] || PYTHON=python3

# ── Scenario defaults ────────────────────────────────────────────────────────
SETTLE="${SMARTWATTS_VALIDATION_PER_CORE_FREQ_SETTLE:-60}"
PRE_WAIT="${SMARTWATTS_VALIDATION_PER_CORE_FREQ_PRE_WAIT:-30}"
POST_WAIT="${SMARTWATTS_VALIDATION_PER_CORE_FREQ_POST_WAIT:-30}"
# Extra runway so the stressor keeps running for the whole SETTLE window and
# self-terminates (we never kill it by PID).
STRESS_MARGIN=5

FREQS_AVAILABLE_MHZ=()
FREQ_MIN_MHZ=""
FREQ_MAX_MHZ=""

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
_LEANED=0

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="$TOP_DIR/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found in $TOP_DIR"; exit 1; }
    source "$env_file"

    for var in SYSTEM WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done

    _parse_idle_cpus
    _compute_masks

    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]      || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    if [[ "$IRQ_CPU" == "$WORKLOAD_CPU" ]]; then
        echo "ERROR: IRQ_CPU ($IRQ_CPU) and WORKLOAD_CPU ($WORKLOAD_CPU) cannot be the same core."
        exit 1
    fi

    # Auto-detect the SMT sibling of the workload CPU: both threads of a
    # physical core share one clock, so the sibling must follow the workload
    # core's frequency or the core clock rises with the other cores.
    local siblings
    siblings=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/topology/thread_siblings_list" 2>/dev/null || true)
    if [[ -z "$siblings" ]]; then
        echo "WARNING: Cannot read thread_siblings_list for CPU ${WORKLOAD_CPU}; assuming no SMT sibling."
        WORKLOAD_SIBLING="$WORKLOAD_CPU"
    else
        WORKLOAD_SIBLING=$(echo "$siblings" | tr ',' '\n' | grep -v "^${WORKLOAD_CPU}$" | head -1 || true)
        if [[ -z "$WORKLOAD_SIBLING" ]]; then
            echo "  Workload CPU ${WORKLOAD_CPU} has no SMT sibling."
            WORKLOAD_SIBLING="$WORKLOAD_CPU"
        fi
    fi

    _populate_online_cpus
    _read_available_freqs
}

_populate_online_cpus() {
    ONLINE_CPU_ARRAY=()
    local online_str
    online_str=$(cat /sys/devices/system/cpu/online 2>/dev/null) || {
        echo "ERROR: Cannot read /sys/devices/system/cpu/online"
        exit 1
    }
    IFS=',' read -ra _parts <<< "$online_str"
    for _part in "${_parts[@]}"; do
        if [[ "$_part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            for (( _c = ${BASH_REMATCH[1]}; _c <= ${BASH_REMATCH[2]}; _c++ )); do
                ONLINE_CPU_ARRAY+=("$_c")
            done
        else
            ONLINE_CPU_ARRAY+=("$_part")
        fi
    done
}

_estimate_minutes() {
    local n=$1
    local per_exp=$(( PRE_WAIT + SETTLE + POST_WAIT + PRE_WAIT + SETTLE + POST_WAIT ))
    echo $(( ( WARMUP_DURATION + n * per_exp ) / 60 ))
}

# ─── CPU helpers ──────────────────────────────────────────────────────────────

_disable_cstates_all() {
    for cpu in "${ONLINE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
}

_enable_cstates_all() {
    for cpu in "${ONLINE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
}

_set_all_freq() {
    local freq=$1
    for cpu in "${ONLINE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" frequency-set -g userspace -d "${freq}MHz" -u "${freq}MHz" 2>/dev/null || true
    done
}

_set_freq_except() {
    local freq=$1
    shift
    local -a exclude=("$@")
    for cpu in "${ONLINE_CPU_ARRAY[@]}"; do
        local skip=0
        for excl in "${exclude[@]}"; do
            [[ "$cpu" == "$excl" ]] && skip=1 && break
        done
        [[ $skip -eq 1 ]] && continue
        cpupower -c "$cpu" frequency-set -g userspace -d "${freq}MHz" -u "${freq}MHz" 2>/dev/null || true
    done
}

_read_actual_freq() {
    local cpu=$1
    awk '{print int($1/1000)}' "/sys/devices/system/cpu/cpu${cpu}/cpufreq/scaling_cur_freq" 2>/dev/null || true
}

_verify_workload_freq() {
    local mhz=$1 label=$2 cpu actual tol=10
    local -a cpus=("$WORKLOAD_CPU")
    [[ "$WORKLOAD_SIBLING" != "$WORKLOAD_CPU" ]] && cpus+=("$WORKLOAD_SIBLING")
    for cpu in "${cpus[@]}"; do
        actual=$(_read_actual_freq "$cpu" || true)
        if [[ -z "$actual" ]]; then
            echo "  WARNING: cannot read scaling_cur_freq of cpu${cpu} (${label})"
            continue
        fi
        if (( actual < mhz - tol || actual > mhz + tol )); then
            echo "  WARNING: [${label}] cpu${cpu} requested ${mhz} MHz but reads ${actual} MHz — workload core frequency is NOT pinned (SMT sibling sharing the core clock?)"
        fi
    done
}

_pin_irqs() {
    for f in /proc/irq/*/smp_affinity; do
        echo "$IRQ_AFFINITY_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
}

_reset_irqs() {
    for f in /proc/irq/*/smp_affinity; do
        echo "$ALL_CPU_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
}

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
    echo "Stopping SmartWatts stack..."
    docker compose -f "$SCENARIO_DIR/docker-compose-${SYSTEM}.yaml" down || true
}

# ─── Workload ─────────────────────────────────────────────────────────────────
# The stressor runs for SETTLE + STRESS_MARGIN and self-terminates. We always
# `wait` for it to exit; we never kill it by PID. The phase's cgroup scope is
# captured from the worker process so `result` can map it to its PowerReport.

_STRESSOR_PID=""

_launch_stressor() {
    local cpu=$1
    taskset -c 0 \
        "$SCRIPT_DIR/stress-ng" \
        -c 1 -t "$(( SETTLE + STRESS_MARGIN ))s" --taskset "$cpu" --cpu-method prime -q &
    _STRESSOR_PID=$!
}

_wait_stressor() {
    _wait_stressor_wrapper "$_STRESSOR_PID" "$(( SETTLE + STRESS_MARGIN + 15 ))" || true
    _STRESSOR_PID=""
}

# Print the cgroup scope dir (docker-<hash>.scope) of the workload's worker.
_wait_worker_scope() {
    local cpu=$1 worker_pid="" ppid scope
    local attempt
    for attempt in $(seq 1 50); do
        for candidate in $(pgrep -f "stress-ng-cpu" 2>/dev/null || true); do
            ppid=$(awk '{print $4}' "/proc/$candidate/stat" 2>/dev/null || true)
            [[ -z "$ppid" ]] && continue
            if tr '\0' ' ' < "/proc/$ppid/cmdline" 2>/dev/null | grep -q "taskset ${cpu}"; then
                worker_pid=$candidate
                break 2
            fi
        done
        sleep 0.2
    done
    if [[ -n "$worker_pid" ]]; then
        scope=$(tr '\0' '\n' < "/proc/$worker_pid/cgroup" 2>/dev/null \
            | sed -n 's|.*stress-ng.slice/\([^/[:space:]]*\).*|\1|p' \
            | head -1)
    fi
    echo "${scope:-}"
}

# ─── Experiment ───────────────────────────────────────────────────────────────

_init_dirs() {
    mkdir -p "$DATA_DIR/sensor-csv"
    chmod 777 "$DATA_DIR" "$DATA_DIR/sensor-csv"
    printf 'start,phase1_start,phase1_stop,phase2_start,phase2_stop,end\n' > "$DATA_DIR/timestamps.csv"
    printf 'exp,phase1_scope,phase1_start,phase1_stop,phase2_scope,phase2_start,phase2_stop\n' > "$DATA_DIR/phases.csv"
    rm -f "$DATA_DIR/sensor-csv"/*.csv
    rm -rf ./extracted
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
    _cleanup_stress_cgroup || true
    _restore_noise || true
}

_run_experiment() {
    local experiment_index=$1
    local scope1 scope2
    local TS_START TS_P1_START TS_P1_STOP TS_P2_START TS_P2_STOP TS_END

    echo "=== Experiment ${experiment_index} ==="
    echo "  WORKLOAD_CPU=${WORKLOAD_CPU}  Freq range: ${FREQ_MIN_MHZ}–${FREQ_MAX_MHZ} MHz"
    TS_START=$(date +%s)

    # ── Phase 1: all cores at the lowest available frequency step ────────────
    echo "  [Phase 1] all cores → ${FREQ_MIN_MHZ} MHz (settle ${PRE_WAIT}s, workload ${SETTLE}s)"
    _set_all_freq "$FREQ_MIN_MHZ"
    _pin_irqs
    sleep "${PRE_WAIT}"
    _verify_workload_freq "$FREQ_MIN_MHZ" "phase 1"
    TS_P1_START=$(date +%s)
    _launch_stressor "${WORKLOAD_CPU}"
    scope1=$(_wait_worker_scope "${WORKLOAD_CPU}")
    echo "  → phase 1 cgroup scope: ${scope1:-unknown}"
    sleep "${SETTLE}"
    echo "  Waiting for phase 1 stressor to exit..."
    _wait_stressor
    TS_P1_STOP=$(date +%s)
    sleep "${POST_WAIT}"

    # ── Phase 2: all cores max except workload core (and its SMT sibling) ─────
    echo "  [Phase 2] all cores → ${FREQ_MAX_MHZ} MHz, workload core (+ SMT sibling ${WORKLOAD_SIBLING}) stays at ${FREQ_MIN_MHZ} MHz (settle ${PRE_WAIT}s, workload ${SETTLE}s)"
    _set_freq_except "$FREQ_MAX_MHZ" "$WORKLOAD_CPU" "$WORKLOAD_SIBLING"
    sleep "${PRE_WAIT}"
    _verify_workload_freq "$FREQ_MIN_MHZ" "phase 2"
    TS_P2_START=$(date +%s)
    _launch_stressor "${WORKLOAD_CPU}"
    scope2=$(_wait_worker_scope "${WORKLOAD_CPU}")
    echo "  → phase 2 cgroup scope: ${scope2:-unknown}"
    sleep "${SETTLE}"
    echo "  Waiting for phase 2 stressor to exit..."
    _wait_stressor
    TS_P2_STOP=$(date +%s)
    sleep "${POST_WAIT}"
    _reset_irqs

    TS_END=$(date +%s)

    printf '%s,%s,%s,%s,%s,%s\n' \
        "$TS_START" "$TS_P1_START" "$TS_P1_STOP" "$TS_P2_START" "$TS_P2_STOP" "$TS_END" \
        >> "$DATA_DIR/timestamps.csv"
    printf '%s,%s,%s,%s,%s,%s,%s\n' \
        "$experiment_index" "$scope1" "$TS_P1_START" "$TS_P1_STOP" "$scope2" "$TS_P2_START" "$TS_P2_STOP" \
        >> "$DATA_DIR/phases.csv"

    echo "  Experiment ${experiment_index} done."
}

# ─── Offline commands ────────────────────────────────────────────────────────

# Per-tag result hook used by _result_many (common.sh).
_scenario_result() {
    local tag=$1 out_dir=$2 res_dir=$3
    local ts_csv="$out_dir/timestamps.csv"
    [[ -f "$ts_csv" ]] || { echo "ERROR: $ts_csv not found (infer output lacks timestamps)"; return 1; }
    [[ -f "$out_dir/phases.csv" ]] || { echo "ERROR: $out_dir/phases.csv not found (infer output lacks the phase manifest)"; return 1; }

    echo "=== Extracting from inferred PowerReports ($out_dir) ==="
    mkdir -p "$out_dir/extracted"
    SMARTWATTS_DATA_DIR="$out_dir" \
    TIMESTAMPS_CSV="$ts_csv" \
    OUTPUT_DIR="$out_dir/extracted" \
        "$SCRIPT_DIR/extract.sh"

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"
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
# Computes the per-phase mean / difference / relative error metrics.
_result_cmd() {
    _parse_flags "$@" || return 1
    local images=("${_REST[@]}")
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    if [[ ! -d "$DATA_DIR/sensor-csv" ]] || [[ ! -f "$DATA_DIR/phases.csv" ]]; then
        echo "ERROR: no experiment data found at $DATA_DIR (missing sensor-csv/ or phases.csv)."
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
    if [[ ! -d "$DATA_DIR/sensor-csv" ]] || [[ ! -f "$DATA_DIR/phases.csv" ]]; then
        echo "ERROR: no experiment data found at $DATA_DIR (missing sensor-csv/ or phases.csv)."
        echo "  Run  $0 collect <N>  first."
        return 1
    fi
    local rc=0
    _summary_many "$DATA_DIR/sensor-csv" "$DATA_DIR" "$RESULTS_DIR" "$SCENARIO_DIR" "${images[@]}" || rc=1
    "$PYTHON" "$SCRIPT_DIR/validation/summary.py" \
        --scenario per-core-freq-error \
        --results-dir "$RESULTS_DIR" || rc=1
    echo "  → Summary saved to $RESULTS_DIR/summary.csv and $RESULTS_DIR/summary.md"
    return $rc
}

# plot [--system <sys>] [images...] — regenerate plots + metrics from saved data.
_plot_cmd() {
    _parse_flags "$@" || return 1
    local plot_args=()
    local images=()
    for _a in "${_REST[@]}"; do
        case "$_a" in
            -*) plot_args+=("$_a") ;;
            *) images+=("$_a") ;;
        esac
    done
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    local tag rc=0
    for img in "${images[@]}"; do
        tag=$(_image_tag "$img")
        if [[ ! -d "$DATA_DIR/$tag" ]]; then
            echo "  No inference output for tag '$tag' at $DATA_DIR/$tag, skipping."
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

# ─── Plotting ─────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="$DATA_DIR/$tag"
    [[ -d "$data_dir/extracted" ]] || { echo "  No extracted data for $tag, skipping plots."; return; }
    local extracted="$data_dir/extracted"

    echo "  Plotting $tag..."
    for metric_dir in host consumer; do
        [[ -d "$extracted/$metric_dir" ]] || continue
        "$PYTHON" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/$metric_dir" \
            --metrics consumption \
            --y-label "Power (W)" \
            --output "$extracted/consumption_${metric_dir}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done

    if [[ -d "$extracted/rapl" ]]; then
        "$PYTHON" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/rapl" \
            --metrics power_w \
            --y-label "Power (W)" \
            --output "$extracted/consumption_rapl.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
}

_curate_graphs() {
    local tag=$1
    local src="$DATA_DIR/$tag"
    local dst="$RESULTS_DIR/$tag"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_consumer.png consumption_rapl.png; do
        [[ -f "$src/extracted/$f" ]] && cp "$src/extracted/$f" "$dst/$f"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="$DATA_DIR/$tag"
    local results_dir="$RESULTS_DIR/$tag"
    [[ -f "$data_dir/phases.csv" ]] || return 0
    mkdir -p "$results_dir"
    echo "  Computing per-phase frequency error metrics..."
    "$PYTHON" "$SCENARIO_DIR/metrics.py" \
        --output-dir "$data_dir" \
        --phases "$data_dir/phases.csv" \
        --out "$results_dir/metrics"
    echo "  → Metrics saved to $results_dir/metrics"
}

# ─── CLI / dispatch ──────────────────────────────────────────────────────────

ORIG_PWD="$(pwd)"
cd "$TOP_DIR"
_load_env

TARGET_SYSTEM="$SYSTEM"
NO_ARCHIVE=0
_REST=()
_FLAG_INPUT=""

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
            --system) [[ $# -ge 2 ]] || { echo "ERROR: --system needs a value"; return 1; }
                TARGET_SYSTEM="$2"; shift 2 ;;
            --no-archive) NO_ARCHIVE=1; shift ;;
            --input) [[ $# -ge 2 ]] || { echo "ERROR: --input needs a value"; return 1; }
                _FLAG_INPUT="$2"; shift 2 ;;
            *) _REST+=("$1"); shift ;;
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

    local ESTIMATED
    ESTIMATED=$(_estimate_minutes "$n")
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  SmartWatts per-core frequency error — ${n} experiment(s)"
    printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
    echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}  |  Workload SMT sibling: ${WORKLOAD_SIBLING}"
    echo "  Frequencies (cpupower): ${FREQS_AVAILABLE_MHZ[*]} MHz  |  min=${FREQ_MIN_MHZ} max=${FREQ_MAX_MHZ}"
    echo "  Timings: SETTLE=${SETTLE}s  PRE_WAIT=${PRE_WAIT}s  POST_WAIT=${POST_WAIT}s  WARMUP=${WARMUP_DURATION}s"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    sleep 3

    sudo -v
    trap _cleanup EXIT

    _cleanup_stress_cgroup
    _check_isolcpus
    _check_governor
    _reduce_noise

    echo "  Disabling C-states on all online cores..."
    _disable_cstates_all

    # _warmup

    _init_dirs
    _start_smartwatts
    _wait_for_sensor_csv

    for i in $(seq 1 "$n"); do
        _run_experiment "$i"
    done

    _stop_smartwatts
    _cleanup_stress_cgroup
    _restore_noise

    mkdir -p "$DATA_DIR"

    _CLEANED=1

    [[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
        chown -R "${OWNER_USER}:${OWNER_GROUP}" "$SCENARIO_DIR/"

    echo ""
    echo "Done. Sensor CSVs in $DATA_DIR/sensor-csv"
    echo "Run offline inference + metrics:  $0 all [images...]  or  $0 infer [images...]"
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
