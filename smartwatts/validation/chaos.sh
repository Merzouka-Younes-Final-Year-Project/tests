#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# chaos.sh — SmartWatts chaos experiment (seeded-random multi-phase runner)
#
# Runs a seeded-random multi-phase experiment on SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS.
# Per phase each CPU is randomly assigned one of four states: idle,
# busy-fixed-freq (C-states on/off), or turbo (ondemand + boost). After every K
# chaotic phases a [validation_idle, validation_busy] pair is injected for
# post-hoc model-error validation.
#
# Data collection only: the hwpc-sensor writes local CSVs
# (data/sensor-csv/{rapl,msr,core}.csv). Formula inference is not live — the
# stock formula's CSV puller is non-streaming — so replay happens later via
# extract-error.sh.
#
# Usage:
#   ./smartwatts/validation/chaos.sh collect <total_seconds> [--system <sys>]
#   ./smartwatts/validation/chaos.sh all [--no-archive] [--system <sys>] <total_seconds> [images...]
#   ./smartwatts/validation/chaos.sh infer --input <dir> [--system <sys>] [images...]
#   ./smartwatts/validation/chaos.sh process [--system <sys>] [images...]
#   ./smartwatts/validation/chaos.sh result [--system <sys>] [images...]
#   ./smartwatts/validation/chaos.sh summary [--system <sys>] [images...]
#   ./smartwatts/validation/chaos.sh plot [--system <sys>] [images...]
#   ./smartwatts/validation/chaos.sh <total_seconds>     (alias for collect)
#   ./smartwatts/validation/chaos.sh --dry-run <total_seconds>
#
# collect      capture sensor CSVs only (data/<SYSTEM>/sensor-csv/)
# infer        run the formula (CSV replay) per image against a sensor-CSV dir,
#              writing PowerReports to data/<SYSTEM>/<tag>/ (default input:
#              the collected data/<SYSTEM>/sensor-csv/)
# process      infer + result + summary for each image
# result       compute validation metrics per tag → results/<SYSTEM>/<tag>/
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
#   SYSTEM                       — hardware identifier (docker-compose-${SYSTEM}.yaml)
#   IRQ_CPU                      — IRQ sink CPU (used by common.sh helpers)
#   SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS — CPUs to manipulate (no 0!)
#
# Optional .env variables:
#   SMARTWATTS_VALIDATION_CHAOS_PHASE_LEN          — phase length in seconds (default 30)
#   SMARTWATTS_VALIDATION_CHAOS_VALIDATION_INTERVAL — inject [idle,busy] after K chaos phases (default 3)
#   SMARTWATTS_VALIDATION_CHAOS_SEED               — seed override (default: script-level CHAOS_SEED)
#
# The orchestrator stays on CPU 0: 0 must not be in AVAILABLE_CPUS, and all
# stress-ng launchers are pinned via taskset -c 0.
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCENARIO_DIR="$SCRIPT_DIR/validation/chaos"
INFER_CONTAINER_PREFIX="$(basename "$SCENARIO_DIR")"

source "$TOP_DIR/common.sh"

PYTHON="$TOP_DIR/venv/bin/python"
[[ -x "$PYTHON" ]] || PYTHON=python3

# ── Chaos-specific defaults ───────────────────────────────────────────────────
CHAOS_SEED=42
CHAOS_PHASE_LEN="${SMARTWATTS_VALIDATION_CHAOS_PHASE_LEN:-30}"
CHAOS_VALIDATION_INTERVAL="${SMARTWATTS_VALIDATION_CHAOS_VALIDATION_INTERVAL:-3}"
# Max core event set that still schedules with the NMI watchdog holding 1 GP
# counter (see docs/issues.md). Per-SYSTEM, kept in sync with
# docker-compose-${SYSTEM}.yaml. Names are perf-compatible (the feasibility
# check uses perf, while the sensor itself uses libpfm4 names).
#
# Intel: 3 GP + 3 fixed (4 GP demand with watchdog, 4 GP budget).
CHAOS_CORE_EVENTS_INTEL="UNHALTED_REFERENCE_CYCLES,CPU_CLK_THREAD_UNHALTED:THREAD_P,INSTRUCTIONS_RETIRED,LLC_MISSES,UOPS_RETIRED:ALL,L2_RQSTS:MISS"
# AMD Zen 2: no fixed counters, 6 GP per core; watchdog holds 1 -> 5 free.
# 5 events (5 GP + 1 watchdog = 6 of 6, exactly fits).
CHAOS_CORE_EVENTS_AMD="cycles,instructions,uops_retired,branches,cache-misses"
CHAOS_CORE_EVENTS=""
CHAOS_WORKER_MARGIN=5

EXPERIMENT_DIR="$SCENARIO_DIR/experiment"
SYSTEM_DIR="$EXPERIMENT_DIR/${SYSTEM:-}"
DATA_DIR="$SYSTEM_DIR/data"
RESULTS_DIR="$SYSTEM_DIR/results"
PLAN_JSON="$DATA_DIR/plan.json"

CHAOS_CPU_ARRAY=()
CHAOS_FREQS_MHZ=()
PHASE_PIDS=()
_CLEANED=0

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

# ─── Environment ──────────────────────────────────────────────────────────────

_load_env() {
    local env_file="$TOP_DIR/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found in $TOP_DIR"; exit 1; }
    source "$env_file"

    for var in SYSTEM IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done

    if [[ "$SYSTEM" == "amd" ]]; then
        CHAOS_CORE_EVENTS="$CHAOS_CORE_EVENTS_AMD"
    else
        CHAOS_CORE_EVENTS="$CHAOS_CORE_EVENTS_INTEL"
    fi

    local available="${SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS:-}"
    [[ -n "$available" ]] || {
        echo "ERROR: SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS is not set in .env"
        exit 1
    }

    CHAOS_CPU_ARRAY=()
    IFS=',' read -ra _raw <<< "$available"
    for _token in "${_raw[@]}"; do
        if [[ "$_token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            for (( _c = ${BASH_REMATCH[1]}; _c <= ${BASH_REMATCH[2]}; _c++ )); do
                CHAOS_CPU_ARRAY+=("$_c")
            done
        elif [[ "$_token" =~ ^[0-9]+$ ]]; then
            CHAOS_CPU_ARRAY+=("$_token")
        else
            echo "ERROR: Unrecognised token '$_token' in SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS='$available'"
            exit 1
        fi
    done
    (( ${#CHAOS_CPU_ARRAY[@]} > 0 )) || { echo "ERROR: AVAILABLE_CPUS parsed to an empty list"; exit 1; }

    for _c in "${CHAOS_CPU_ARRAY[@]}"; do
        if (( _c == 0 )); then
            echo "ERROR: CPU 0 is in SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS."
            echo "  The orchestrator stays pinned to CPU 0; it must not be manipulated."
            exit 1
        fi
        if [[ ! -d "/sys/devices/system/cpu/cpu${_c}" ]]; then
            echo "ERROR: CPU ${_c} does not exist or is offline."
            exit 1
        fi
    done

    CHAOS_SEED="${SMARTWATTS_VALIDATION_CHAOS_SEED:-$CHAOS_SEED}"

    _compute_masks
    _read_hw_freq "${CHAOS_CPU_ARRAY[0]}"
    _read_available_freqs
}

_read_available_freqs() {
    CHAOS_FREQS_MHZ=()
    local line
    line=$(cpupower frequency-info 2>/dev/null | sed -n 's/.*available frequency steps: *//p' | head -1)
    [[ -n "$line" ]] || {
        echo "ERROR: could not read 'available frequency steps' from cpupower frequency-info."
        exit 1
    }
    local freqs
    freqs=$(echo "$line" | tr ',' '\n' | awk '
        { v = $1 * 1; if ($2 == "GHz") v *= 1000; if (v > 0) printf "%d\n", v }' | sort -un)
    [[ -n "$freqs" ]] || { echo "ERROR: no frequencies parsed from cpupower frequency-info"; exit 1; }
    while IFS= read -r f; do
        CHAOS_FREQS_MHZ+=("$f")
    done <<< "$freqs"
    echo "Available frequencies: ${CHAOS_FREQS_MHZ[*]} MHz"
}

# ─── Phase plan ───────────────────────────────────────────────────────────────

_generate_plan() {
    local total=$1 output=$2
    shift 2
    mkdir -p "$(dirname "$output")"
    local freqs_csv
    freqs_csv=$(IFS=,; echo "${CHAOS_FREQS_MHZ[*]}")
    python3 "$SCENARIO_DIR/gen_plan.py" \
        --seed "$CHAOS_SEED" \
        --total-seconds "$total" \
        --phase-len "$CHAOS_PHASE_LEN" \
        --cpus "$SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS" \
        --freqs "$freqs_csv" \
        --interval "$CHAOS_VALIDATION_INTERVAL" \
        --output "$output" "$@"
}

_phase_count() {
    python3 - "$PLAN_JSON" <<'PY'
import json, sys
print(len(json.load(open(sys.argv[1]))["phases"]))
PY
}

_phase_type() {
    python3 - "$PLAN_JSON" "$1" <<'PY'
import json, sys
print(json.load(open(sys.argv[1]))["phases"][int(sys.argv[2])]["type"])
PY
}

_phase_cpus() {
    # prints per CPU: cpu state cstates freq_mhz governor
    python3 - "$PLAN_JSON" "$1" <<'PY'
import json, sys
phase = json.load(open(sys.argv[1]))["phases"][int(sys.argv[2])]
for cpu, st in phase["cpus"].items():
    gov = "ondemand" if st["state"] == "turbo" else "userspace"
    freq = st["freq_mhz"] if st["freq_mhz"] is not None else "-"
    print(cpu, st["state"], st["cstates"], freq, gov)
PY
}

# ─── CPU control helpers ──────────────────────────────────────────────────────

_set_cpu_cstates() {
    local cpu=$1 mode=$2
    if [[ "$mode" == "disabled" ]]; then
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    else
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    fi
}

_set_cpu_freq() {
    local cpu=$1 freq=$2
    cpupower -c "$cpu" frequency-set -g userspace -d "${freq}MHz" -u "${freq}MHz" 2>/dev/null || true
}

_set_cpu_ondemand() {
    local cpu=$1
    cpupower -c "$cpu" frequency-set -g ondemand \
        -d "${HW_FREQ_MIN_MHZ}MHz" -u "${HW_FREQ_MAX_MHZ}MHz" 2>/dev/null || \
    cpupower -c "$cpu" frequency-set -g ondemand 2>/dev/null || true
}

# ─── Stress-ng workers ────────────────────────────────────────────────────────
# One worker per (busy CPU, phase). Launched from orchestrator CPU 0 with a -t
# timeout covering the phase; at the phase boundary we only `wait` for them to
# self-terminate (never kill), and the phase-end timestamp is recorded after
# they exit so phases do not overlap.

_launch_worker() {
    local cpu=$1
    taskset -c 0 \
        "$SCRIPT_DIR/stress-ng" \
        -c 1 -t "$(( CHAOS_PHASE_LEN + CHAOS_WORKER_MARGIN ))s" \
        --taskset "$cpu" --cpu-method prime -q &
    PHASE_PIDS+=("$!")
}

_wait_workers() {
    local pid deadline
    deadline=$(( CHAOS_PHASE_LEN + CHAOS_WORKER_MARGIN + 15 ))
    for pid in "${PHASE_PIDS[@]:-}"; do
        _wait_stressor_wrapper "$pid" "$deadline" || true
    done
    PHASE_PIDS=()
}

# ─── Phase execution ──────────────────────────────────────────────────────────

_apply_phase() {
    local i=$1
    local turbo_global=0
    while read -r cpu state cstates freq gov; do
        case "$state" in
            idle)
                _set_cpu_cstates "$cpu" enabled
                _set_cpu_freq "$cpu" "$HW_FREQ_MIN_MHZ"
                ;;
            busy_fixed_cstates_off)
                _launch_worker "$cpu"
                _set_cpu_cstates "$cpu" disabled
                _set_cpu_freq "$cpu" "$freq"
                ;;
            busy_fixed_cstates_on)
                _launch_worker "$cpu"
                _set_cpu_cstates "$cpu" enabled
                _set_cpu_freq "$cpu" "$freq"
                ;;
            turbo)
                _launch_worker "$cpu"
                _set_cpu_cstates "$cpu" "$cstates"
                _set_cpu_ondemand "$cpu"
                turbo_global=1
                ;;
            *)
                echo "ERROR: unknown state '$state' for CPU $cpu in phase $i"
                exit 1
                ;;
        esac
    done < <(_phase_cpus "$i")

    if (( turbo_global )); then
        echo "  Turbo boost: enabled"
        _enable_turbo_boost
    else
        echo "  Turbo boost: disabled"
        _disable_turbo_boost
    fi
}

_record_phase() {
    local i=$1 start=$2 end=$3
    local ptype turbo_global
    ptype=$(_phase_type "$i")
    turbo_global=$(python3 - "$PLAN_JSON" "$i" <<'PY'
import json, sys
print(1 if json.load(open(sys.argv[1]))["phases"][int(sys.argv[2])]["turbo_global"] else 0)
PY
)
    printf '%s,%s,%s,%s\n' "$i" "$ptype" "$start" "$end" >> "$DATA_DIR/timestamps.csv"
    while read -r cpu state cstates freq gov; do
        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$i" "$ptype" "$cpu" "$state" "$cstates" "$freq" "$gov" "$turbo_global" "$start" "$end" \
            >> "$DATA_DIR/manifest.csv"
    done < <(_phase_cpus "$i")
}

_run_phases() {
    local total_phases
    total_phases=$(_phase_count)
    for (( i = 0; i < total_phases; i++ )); do
        local ptype ts_start ts_end
        ptype=$(_phase_type "$i")
        echo "=== Phase $i/$total_phases (${ptype}) ==="
        ts_start=$(date +%s)
        _apply_phase "$i"
        sleep "$CHAOS_PHASE_LEN"
        echo "  Waiting for phase runners to exit..."
        _wait_workers
        ts_end=$(date +%s)
        _record_phase "$i" "$ts_start" "$ts_end"
    done
}

# ─── SmartWatts lifecycle ─────────────────────────────────────────────────────

_start_smartwatts() {
    local compose="$SCENARIO_DIR/docker-compose-${SYSTEM}.yaml"
    [[ -f "$compose" ]] || {
        echo "ERROR: $compose not found."
        echo "  Ship a ${SYSTEM}-specific compose file in validation/chaos/ (e.g. docker-compose-amd.yaml)."
        exit 1
    }
    echo "Starting SmartWatts sensor stack ($compose)..."
    export SYSTEM
    docker compose -f "$compose" up -d
    echo "Waiting for SmartWatts to initialize (20s)..."
    sleep 20
}

_stop_smartwatts() {
    docker compose -f "$SCENARIO_DIR/docker-compose-${SYSTEM}.yaml" down || true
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

_check_pmu_group() {
    echo "Checking core event group schedulability (${CHAOS_CORE_EVENTS})..."
    local out
    out=$(sudo perf stat -e "{${CHAOS_CORE_EVENTS}}" -a -- sleep 2 2>&1 || true)
    if echo "$out" | grep -q "<not counted>"; then
        echo "ERROR: the core event group does not schedule. See smartwatts/docs/issues.md."
        echo "$out" | tail -n 25
        exit 1
    fi
    echo "  Event group fits (NMI watchdog holds one GP counter)."
}

# ─── Cgroup noise reduction ───────────────────────────────────────────────────

ESSENTIAL_CGROUPS=(
    init.scope
    system.slice
    user.slice
    # stress-ng.slice must never be frozen: docker leaves it behind after each
    # run, and freezing it freezes every new stress-ng container at birth
    # (see _cleanup_stress_cgroup in common.sh).
    stress-ng.slice
)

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

# ─── Setup / teardown ─────────────────────────────────────────────────────────

_init_dirs() {
    mkdir -p "$DATA_DIR/sensor-csv"
    chmod 777 "$DATA_DIR" "$DATA_DIR/sensor-csv"
    rm -f "$DATA_DIR/sensor-csv"/*.csv
    printf 'phase_idx,phase_type,start,end\n' > "$DATA_DIR/timestamps.csv"
    printf 'phase_idx,phase_type,cpu,state,cstates,freq_mhz,governor,turbo_global,start_ts,end_ts\n' > "$DATA_DIR/manifest.csv"
    cp "$SCENARIO_DIR/config_smartwatts_csv_${SYSTEM}.json" "$DATA_DIR/config_smartwatts_csv.json" 2>/dev/null || \
    cp "$SCENARIO_DIR/config_smartwatts_csv.json" "$DATA_DIR/config_smartwatts_csv.json"
}

_write_metadata() {
    local total=$1
    local freqs_csv cpus_csv
    freqs_csv=$(IFS=,; echo "${CHAOS_FREQS_MHZ[*]}")
    cpus_csv=$(IFS=,; echo "${CHAOS_CPU_ARRAY[*]}")
    {
        printf 'SEED=%s\n' "$CHAOS_SEED"
        printf 'SYSTEM=%s\n' "$SYSTEM"
        printf 'AVAILABLE_CPUS=%s\n' "$SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS"
        printf 'CPUS_PARSED=%s\n' "$cpus_csv"
        printf 'FREQS_AVAILABLE_MHZ=%s\n' "$freqs_csv"
        printf 'HW_FREQ_MIN_MHZ=%s\n' "$HW_FREQ_MIN_MHZ"
        printf 'HW_FREQ_MAX_MHZ=%s\n' "$HW_FREQ_MAX_MHZ"
        printf 'PHASE_LEN=%s\n' "$CHAOS_PHASE_LEN"
        printf 'VALIDATION_INTERVAL=%s\n' "$CHAOS_VALIDATION_INTERVAL"
        printf 'TOTAL_SECONDS=%s\n' "$total"
        printf 'FORMULA_IMAGES=%s\n' "$(IFS=,; echo "${INFER_IMAGES[*]}")"
    } > "$DATA_DIR/run_metadata.env"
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

# ─── Entry point ──────────────────────────────────────────────────────────────

ORIG_PWD="$(pwd)"
cd "$TOP_DIR"
_load_env

# --system / --no-archive / --input flags shared by the offline commands.
TARGET_SYSTEM="$SYSTEM"
NO_ARCHIVE=0
_REST=()
_FLAG_INPUT=""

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

_system_dirs() {
    SYSTEM_DIR="$EXPERIMENT_DIR/$TARGET_SYSTEM"
    DATA_DIR="$SYSTEM_DIR/data"
    RESULTS_DIR="$SYSTEM_DIR/results"
    PLAN_JSON="$DATA_DIR/plan.json"
}

# ─── Collection ───────────────────────────────────────────────────────────────

_run_collection() {
    local total=$1
    _system_dirs
    [[ "$total" =~ ^[0-9]+$ ]] || { echo "ERROR: total_seconds must be an integer."; return 1; }
    (( total >= CHAOS_PHASE_LEN )) || {
        echo "ERROR: total_seconds must be an integer >= CHAOS_PHASE_LEN ($CHAOS_PHASE_LEN)"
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

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "  SmartWatts Chaos Experiment"
    echo "  Seed: ${CHAOS_SEED}  |  System: ${SYSTEM}"
    echo "  CPUs: ${SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS}  |  Phase len: ${CHAOS_PHASE_LEN}s  |  Validation every ${CHAOS_VALIDATION_INTERVAL} chaos phases"
    echo "  Total: ${total}s  |  Frequencies: ${CHAOS_FREQS_MHZ[*]} MHz"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    sleep 3

    sudo -v
    trap _cleanup EXIT

    _cleanup_stress_cgroup
    _check_governor
    _reduce_noise
    _freeze_cgroups

    _generate_plan "$total" "$PLAN_JSON"
    _init_dirs
    _write_metadata "$total"

    _check_pmu_group
    _start_smartwatts
    _wait_for_sensor_csv

    _run_phases

    _stop_smartwatts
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
    if [[ ! -d "$DATA_DIR/sensor-csv" ]] || [[ ! -f "$DATA_DIR/manifest.csv" ]]; then
        echo "ERROR: no experiment data found at $DATA_DIR (missing sensor-csv/ or manifest.csv)."
        echo "  Run  $0 collect <total_seconds>  first."
        return 1
    fi
    "$SCENARIO_DIR/extract-error.sh" "$DATA_DIR" \
        --output-folder "$out_dir" \
        --results-dir "$res_dir"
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
# Computes validation metrics per tag.
_result_cmd() {
    _parse_flags "$@" || return 1
    local images=("${_REST[@]}")
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    if [[ ! -d "$DATA_DIR/sensor-csv" ]] || [[ ! -f "$DATA_DIR/manifest.csv" ]]; then
        echo "ERROR: no experiment data found at $DATA_DIR (missing sensor-csv/ or manifest.csv)."
        echo "  Run  $0 collect <total_seconds>  first."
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
    if [[ ! -d "$DATA_DIR/sensor-csv" ]] || [[ ! -f "$DATA_DIR/manifest.csv" ]]; then
        echo "ERROR: no experiment data found at $DATA_DIR (missing sensor-csv/ or manifest.csv)."
        echo "  Run  $0 collect <total_seconds>  first."
        return 1
    fi
    local rc=0
    _summary_many "$DATA_DIR/sensor-csv" "$DATA_DIR" "$RESULTS_DIR" "$SCENARIO_DIR" "${images[@]}" || rc=1
    "$PYTHON" "$SCRIPT_DIR/validation/summary.py" \
        --scenario chaos \
        --results-dir "$RESULTS_DIR" || rc=1
    echo "  → Summary saved to $RESULTS_DIR/summary.csv and $RESULTS_DIR/summary.md"
    return $rc
}

# plot [--system <sys>] [images...]
# Regenerates metrics + plots per tag from the saved inference output.
_plot_cmd() {
    _parse_flags "$@" || return 1
    local images=("${_REST[@]}")
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    local tag out_dir res_dir rc=0
    for img in "${images[@]}"; do
        tag=$(_image_tag "$img")
        out_dir="$DATA_DIR/$tag"
        res_dir="$RESULTS_DIR/$tag"
        if [[ ! -d "$out_dir" ]]; then
            echo "  No inference output for tag '$tag' at $out_dir, skipping."
            continue
        fi
        echo "=== Plotting tag '$tag' ==="
        _scenario_result "$tag" "$out_dir" "$res_dir" || rc=1
    done
    return $rc
}

# all [--no-archive] [--system <sys>] <total_seconds> [images...]
_all_cmd() {
    _parse_flags "$@" || return 1
    [[ ${#_REST[@]} -ge 1 ]] || { echo "ERROR: all needs <total_seconds> [images...]"; return 1; }
    local total="${_REST[0]}"
    local images=("${_REST[@]:1}")
    [[ ${#images[@]} -gt 0 ]] || images=("${INFER_IMAGES[@]}")
    if [[ "$TARGET_SYSTEM" != "$SYSTEM" ]]; then
        echo "ERROR: 'all' collects on the current system ($SYSTEM); --system must equal SYSTEM."
        return 1
    fi
    _run_collection "$total" || return 1
    local rc=0
    _infer_cmd "${images[@]}" || rc=1
    _result_cmd "${images[@]}" || rc=1
    _summary_cmd "${images[@]}" || rc=1
    return $rc
}

# ─── Dispatch ────────────────────────────────────────────────────────────────

# On Ctrl-C, stop+remove any live infer containers.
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
        [[ ${#_REST[@]} -eq 1 ]] || { echo "Usage: $0 collect <total_seconds> [--system <sys>]"; exit 1; }
        [[ "$TARGET_SYSTEM" == "$SYSTEM" ]] || {
            echo "ERROR: collect runs on the current system ($SYSTEM); --system must equal SYSTEM."
            exit 1
        }
        _run_collection "${_REST[0]}" ;;
    all)
        shift; _all_cmd "$@" ;;
    --dry-run)
        [[ $# -ge 2 ]] || { echo "Usage: $0 --dry-run <total_seconds>"; exit 1; }
        _generate_plan "$2" "$(mktemp)" --summary ;;
    *)
        if [[ "$CMD" =~ ^[0-9]+$ ]]; then
            _run_collection "$CMD"
        else
            echo "Usage: $0 {collect|all|infer|process|result|summary|plot} ...   or   $0 <total_seconds>"
            echo "  See the header comment for the full CLI."
            exit 1
        fi
        ;;
esac
