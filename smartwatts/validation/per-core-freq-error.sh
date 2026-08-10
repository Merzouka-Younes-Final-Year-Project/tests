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
#                            except the workload core, which stays at the lowest
#                            (so the model sees a high average frequency)
#
# The final metric is how much the inferred power of the workload changed
# between the two phases: mean(phase2) - mean(phase1) and that difference as a
# percentage of mean(phase1). Because each phase launches its own stress-ng
# container, each phase's cgroup scope identifies a PowerReport.csv covering
# only that phase's execution (the consumer only counts while the workload
# runs). Per experiment the means of phase 1 and 2 are reported.
#
# Usage:
#   ./smartwatts/validation/per-core-freq-error.sh <N>
#   ./smartwatts/validation/per-core-freq-error.sh plot [plot-args]
#   ./smartwatts/validation/per-core-freq-error.sh infer --input <dir> [--output <dir>]
#   ./smartwatts/validation/per-core-freq-error.sh result [--output-dir <dir>]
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
#   SMARTWATTS_VALIDATION_PER_CORE_FREQ_IMAGE      — formula image override
#   SMARTWATTS_VALIDATION_FORMULA_IMAGE            — shared formula image default
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCENARIO_DIR="$SCRIPT_DIR/validation/per-core-freq-error"
EXPERIMENT_DIR="$SCENARIO_DIR/experiment"
DATA_DIR="$EXPERIMENT_DIR/data"
RESULTS_DIR="$EXPERIMENT_DIR/results"

source "$TOP_DIR/common.sh"

PYTHON="$TOP_DIR/venv/bin/python"
[[ -x "$PYTHON" ]] || PYTHON=python3

TAGS=(
    smartwatts
)

# ── Scenario defaults ────────────────────────────────────────────────────────
IMAGE="${SMARTWATTS_VALIDATION_PER_CORE_FREQ_IMAGE:-${SMARTWATTS_VALIDATION_FORMULA_IMAGE:-powerapi/smartwatts-formula}}"
SETTLE="${SMARTWATTS_VALIDATION_PER_CORE_FREQ_SETTLE:-60}"
PRE_WAIT="${SMARTWATTS_VALIDATION_PER_CORE_FREQ_PRE_WAIT:-30}"
POST_WAIT="${SMARTWATTS_VALIDATION_PER_CORE_FREQ_POST_WAIT:-30}"
# Extra runway so the stressor keeps running for the whole SETTLE window and
# self-terminates (we never kill it by PID).
STRESS_MARGIN=5

FREQS_AVAILABLE_MHZ=()
FREQ_MIN_MHZ=""
FREQ_MAX_MHZ=""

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
    local n=$1 num_tags=${#TAGS[@]}
    local per_exp=$(( PRE_WAIT + SETTLE + POST_WAIT + PRE_WAIT + SETTLE + POST_WAIT ))
    local total=$(( WARMUP_DURATION + n * per_exp ))
    echo $(( num_tags * total / 60 ))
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
    echo "Starting SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" up -d
    echo "Waiting for SmartWatts to initialize (20s)..."
    sleep 20
}

_stop_smartwatts() {
    echo "Stopping SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" down || true
}

_clean_smartwatts_data() {
    echo "Stopping SmartWatts stack before cleaning..."
    _stop_smartwatts
    echo "Cleaning SmartWatts sensor data..."
    "$SCRIPT_DIR/cleanup.sh"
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
    wait "$_STRESSOR_PID" 2>/dev/null || true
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
    mkdir -p ./data
    chmod 777 ./data
    printf 'start,phase1_start,phase1_stop,phase2_start,phase2_stop,end\n' > ./data/timestamps.csv
    printf 'exp,phase1_scope,phase1_start,phase1_stop,phase2_scope,phase2_start,phase2_stop\n' > ./data/phases.csv
    rm -rf ./extracted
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
    TS_P1_START=$(date +%s)
    _launch_stressor "${WORKLOAD_CPU}"
    scope1=$(_wait_worker_scope "${WORKLOAD_CPU}")
    echo "  → phase 1 cgroup scope: ${scope1:-unknown}"
    sleep "${SETTLE}"
    echo "  Waiting for phase 1 stressor to exit..."
    _wait_stressor
    TS_P1_STOP=$(date +%s)
    sleep "${POST_WAIT}"

    # ── Phase 2: all cores max except workload core stays at min ─────────────
    echo "  [Phase 2] all cores → ${FREQ_MAX_MHZ} MHz, workload core → ${FREQ_MIN_MHZ} MHz (settle ${PRE_WAIT}s, workload ${SETTLE}s)"
    _set_freq_except "$FREQ_MAX_MHZ" "$WORKLOAD_CPU"
    sleep "${PRE_WAIT}"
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
        >> ./data/timestamps.csv
    printf '%s,%s,%s,%s,%s,%s,%s\n' \
        "$experiment_index" "$scope1" "$TS_P1_START" "$TS_P1_STOP" "$scope2" "$TS_P2_START" "$TS_P2_STOP" \
        >> ./data/phases.csv

    echo "  Experiment ${experiment_index} done."
}

# ─── Inference & results (offline) ───────────────────────────────────────────

# infer --input <dir> [--output <dir> default formula-output]
# Runs the formula (CSV replay) over a captured sensor-CSV folder.
_infer_cmd() {
    local input="" output="formula-output" config meta
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --input)  [[ $# -ge 2 ]] || { echo "ERROR: --input needs a value"; return 1; }; input="$2"; shift 2;;
            --output) [[ $# -ge 2 ]] || { echo "ERROR: --output needs a value"; return 1; }; output="$2"; shift 2;;
            *) echo "Unknown option: $1"; echo "Usage: $0 infer --input <dir> [--output <dir>]"; return 1;;
        esac
    done
    [[ -n "$input" ]] || { echo "ERROR: --input is required"; return 1; }
    [[ "$input" == /* ]] || input="$ORIG_PWD/$input"
    [[ "$output" == /* ]] || output="$ORIG_PWD/$output"
    config="$SCENARIO_DIR/config_smartwatts_csv_${SYSTEM}.json"
    [[ -f "$config" ]] || config="$SCENARIO_DIR/config_smartwatts_csv.json"
    _run_formula_replay "$input" "$output" "$config" "$IMAGE"
    for meta in timestamps.csv phases.csv run_metadata.env config_smartwatts_csv.json; do
        [[ -f "$input/$meta" ]] && cp "$input/$meta" "$output/$meta" 2>/dev/null || true
    done
    echo "  Inference done. Run  $0 result --output-dir \"$output\"  to compute metrics."
}

# result [--output-dir <dir> default formula-output]
# Computes the per-phase mean / difference / relative error metrics.
_result_cmd() {
    local output_dir="formula-output"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --output-dir) [[ $# -ge 2 ]] || { echo "ERROR: --output-dir needs a value"; return 1; }; output_dir="$2"; shift 2;;
            *) echo "Unknown option: $1"; echo "Usage: $0 result [--output-dir <dir>]"; return 1;;
        esac
    done
    [[ -d "$output_dir" ]] || { echo "ERROR: output dir not found: $output_dir"; return 1; }
    [[ "$output_dir" == /* ]] || output_dir="$ORIG_PWD/$output_dir"
    [[ -d "$output_dir" ]] || { echo "ERROR: output dir not found: $output_dir"; return 1; }
    [[ -f "$output_dir/phases.csv" ]] || { echo "ERROR: $output_dir/phases.csv not found (infer output lacks the phase manifest)"; return 1; }
    "$PYTHON" "$SCENARIO_DIR/metrics.py" \
        --output-dir "$output_dir" \
        --phases "$output_dir/phases.csv" \
        --out "$output_dir/metrics"
}

# ─── Plotting ─────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="$DATA_DIR/${SYSTEM}/${tag}"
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
    local src="$DATA_DIR/${SYSTEM}/${tag}"
    local dst="$RESULTS_DIR/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_consumer.png consumption_rapl.png; do
        [[ -f "$src/extracted/$f" ]] && cp "$src/extracted/$f" "$dst/$f"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="$DATA_DIR/${SYSTEM}/${tag}"
    local results_dir="$RESULTS_DIR/${SYSTEM}/${tag}"
    [[ -f "$data_dir/phases.csv" ]] || return 0
    mkdir -p "$results_dir"
    echo "  Computing per-phase frequency error metrics..."
    "$PYTHON" "$SCENARIO_DIR/metrics.py" \
        --output-dir "$data_dir" \
        --phases "$data_dir/phases.csv" \
        --out "$results_dir/metrics"
    echo "  → Metrics saved to $results_dir/metrics"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

ORIG_PWD="$(pwd)"
cd "$TOP_DIR"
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
        _curate_graphs "$tag"
        _report_metrics "$tag"
    done
    exit 0
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 <N>  or  $0 plot [plot-args]  or  $0 infer ...  or  $0 result ..."
    exit 1
fi

echo "Archiving existing data and results..."
_archive_all_existing "$EXPERIMENT_DIR"

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  SmartWatts per-core frequency error — ${N} experiment(s), ${#TAGS[@]} tag(s)"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}"
echo "  Frequencies (cpupower): ${FREQS_AVAILABLE_MHZ[*]} MHz  |  min=${FREQ_MIN_MHZ} max=${FREQ_MAX_MHZ}"
echo "  Timings: SETTLE=${SETTLE}s  PRE_WAIT=${PRE_WAIT}s  POST_WAIT=${POST_WAIT}s  WARMUP=${WARMUP_DURATION}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

for tag in "${TAGS[@]}"; do
    echo "════════════════════════════════════════════════════"
    echo "  TAG: $tag"
    echo "════════════════════════════════════════════════════"

    sudo -v
    _check_isolcpus
    _check_governor
    _reduce_noise

    echo "  Disabling C-states on all online cores..."
    _disable_cstates_all

    _warmup

    _clean_smartwatts_data
    _init_dirs
    _start_smartwatts

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    _stop_smartwatts

    echo "Extracting SmartWatts data (for reference plots)..."
    "$SCRIPT_DIR/extract.sh"

    _restore_noise

    local_data="$DATA_DIR/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"
    if [[ -d ./extracted ]]; then
        cp -r ./extracted "$local_data/extracted"
        rm -rf ./extracted
    fi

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
echo "Re-plot anytime:  ./smartwatts/validation/per-core-freq-error.sh plot [extra-args]"
