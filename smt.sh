#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# smt.sh — SMT validation experiments
#
# Usage:
#   ./smt.sh <N>          Run N experiments per tag (full pipeline)
#   ./smt.sh plot [ARGS]  Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM            — hardware identifier, used in output paths
#   WORKLOAD_CPU      — core index of stressor
#   IDLE_CPUS         — idle CPU list
#   IRQ_CPU           — IRQ sink CPU
#
# Optional .env variables (defaults to WORKLOAD_CPU / TARGET_CPU):
#   SMT_WORKLOAD_CPU   — CPU for the workload stressor
#   SMT_SEPARATE_CPU_1 — first separate physical core (different from ADJACENT_CPU)
#   SMT_SEPARATE_CPU_2 — second separate physical core (different from the others)
#
# Timing variables (set in .env, defaults below):
#   SMT_PRE_STRESS    — idle before/after stress (default: 30)
#   SMT_POST_STRESS   — idle after stress (default: 30)
#   SETTLE            — concurrent stress duration (default: 60)
#   WARMUP_DURATION   — warm-up before experiments (default: 300)
#
# ADJACENT_CPU is auto-detected from thread_siblings_list of SMT_WORKLOAD_CPU.
# Both separate cores must be on distinct physical cores and differ from
# ADJACENT_CPU and each other.
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── SMT-specific defaults ────────────────────────────────────────────────────
SMT_PRE_STRESS=30
SMT_POST_STRESS=30
SETTLE=60

TAGS=(
    v_test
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

    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]      || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    [[ "$IRQ_CPU" != "$WORKLOAD_CPU" ]] || {
        echo "ERROR: IRQ_CPU ($IRQ_CPU) and WORKLOAD_CPU ($WORKLOAD_CPU) cannot be the same core."
        exit 1
    }

    [[ "$FREQUENCY" =~ ^[0-9]+$ ]] || { echo "ERROR: FREQUENCY must be a positive integer (MHz)"; exit 1; }

    _compute_masks
    _read_hw_freq "$WORKLOAD_CPU"

    SMT_WORKLOAD_CPU="${SMT_WORKLOAD_CPU:-$WORKLOAD_CPU}"
    SMT_SEPARATE_CPU_1="${SMT_SEPARATE_CPU_1:-${TARGET_CPU:-}}"
    SMT_SEPARATE_CPU_2="${SMT_SEPARATE_CPU_2:-}"
    if [[ -z "$SMT_SEPARATE_CPU_1" ]]; then
        echo "ERROR: SMT_SEPARATE_CPU_1 (or TARGET_CPU) is not set in .env"
        exit 1
    fi
    if [[ -z "$SMT_SEPARATE_CPU_2" ]]; then
        echo "ERROR: SMT_SEPARATE_CPU_2 is not set in .env"
        exit 1
    fi

    # Auto-detect adjacent SMT sibling
    local siblings
    siblings=$(cat "/sys/devices/system/cpu/cpu${SMT_WORKLOAD_CPU}/topology/thread_siblings_list" 2>/dev/null || true)
    if [[ -z "$siblings" ]]; then
        echo "ERROR: Cannot read thread_siblings_list for CPU ${SMT_WORKLOAD_CPU}."
        exit 1
    fi
    ADJACENT_CPU=$(echo "$siblings" | tr ',' '\n' | grep -v "^${SMT_WORKLOAD_CPU}$" | head -1)
    if [[ -z "$ADJACENT_CPU" ]]; then
        echo "ERROR: CPU ${SMT_WORKLOAD_CPU} has no SMT sibling (not a hyperthread)."
        exit 1
    fi

    # Validate all four cores are distinct
    local all_cores=("$SMT_WORKLOAD_CPU" "$ADJACENT_CPU" "$SMT_SEPARATE_CPU_1" "$SMT_SEPARATE_CPU_2")
    for ((i = 0; i < ${#all_cores[@]}; i++)); do
        for ((j = i + 1; j < ${#all_cores[@]}; j++)); do
            if [[ "${all_cores[$i]}" == "${all_cores[$j]}" ]]; then
                echo "ERROR: duplicate core assignment: ${all_cores[$i]}"
                echo "  SMT_WORKLOAD_CPU=$SMT_WORKLOAD_CPU  ADJACENT_CPU=$ADJACENT_CPU"
                echo "  SMT_SEPARATE_CPU_1=$SMT_SEPARATE_CPU_1  SMT_SEPARATE_CPU_2=$SMT_SEPARATE_CPU_2"
                exit 1
            fi
        done
    done
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    local per_experiment=$(( SMT_PRE_STRESS + SETTLE + SMT_POST_STRESS ))
    local per_tag=$(( WARMUP_DURATION + n * per_experiment ))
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

    _smt_orig_commit=$(git -C "$scaphandre_dir" rev-parse HEAD)
    _smt_orig_branch=$(git -C "$scaphandre_dir" symbolic-ref --short HEAD 2>/dev/null || echo "")

    _smt_restore_repo() {
        if [[ -n "$_smt_orig_branch" ]]; then
            git -C "$scaphandre_dir" checkout "$_smt_orig_branch" 2>/dev/null || true
        else
            git -C "$scaphandre_dir" checkout main 2>/dev/null || git -C "$scaphandre_dir" checkout master 2>/dev/null || true
        fi
    }
    trap _smt_restore_repo EXIT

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
    _smt_restore_repo
}

_compute_timeout() {
    echo $(( 2 + N * ( SMT_PRE_STRESS + SETTLE + SMT_POST_STRESS ) + 30 ))
}

_extract_smt_consumers() {
    local data_dir="./data"

    echo "Extracting SMT consumers..."
    mkdir -p "$data_dir/consumers/old"
    if ls "$data_dir/consumers"/*.json &>/dev/null 2>/dev/null; then
        mv "$data_dir/consumers"/*.json "$data_dir/consumers/old/" 2>/dev/null || true
    fi

    # Read start timestamps (skip header, same logic as extract.sh)
    local start_ts=()
    while IFS= read -r ts; do
        [[ -n "$ts" ]] && start_ts+=("$ts")
    done < <(awk -F, 'NR>1 {print $1}' "$data_dir/timestamps.csv")
    local n=${#start_ts[@]}
    [[ $n -eq 0 ]] && return

    # Get experiment numbers from extract.sh output (sorted)
    local sorted_exps=()
    for f in "$data_dir/socket"/*.json; do
        [[ -f "$f" ]] || continue
        local num=$(basename "$f" .json)
        [[ "$num" =~ ^[0-9]+$ ]] && sorted_exps+=("$num")
    done
    IFS=$'\n' sorted_exps=($(sort -n <<<"${sorted_exps[*]}"))
    unset IFS
    [[ ${#sorted_exps[@]} -eq 0 ]] && sorted_exps=($(seq 1 "$n"))

    # Load PID arrays
    local wl_pids adj_pids s1_pids s2_pids
    wl_pids=$(paste -sd, "$data_dir/workload_pids.txt" 2>/dev/null) || true
    adj_pids=$(paste -sd, "$data_dir/adjacent_pids.txt" 2>/dev/null) || true
    s1_pids=$(paste -sd, "$data_dir/separate_1_pids.txt" 2>/dev/null) || true
    s2_pids=$(paste -sd, "$data_dir/separate_2_pids.txt" 2>/dev/null) || true

    for i in $(seq 0 $((n - 1))); do
        local exp_num="${sorted_exps[$i]}"
        local start="${start_ts[$i]}"

        local end
        if [[ $((i + 1)) -lt $n ]]; then
            end="${start_ts[$((i + 1))]}"
        else
            end=9999999999
        fi

        echo "[$(jq \
            --argjson s "$start" \
            --argjson e "$end" \
            --argjson wl "[$wl_pids]" \
            --argjson adj "[$adj_pids]" \
            --argjson s1 "[$s1_pids]" \
            --argjson s2 "[$s2_pids]" \
            '
            select(.host.timestamp >= $s and .host.timestamp < $e)
            | .consumers as $all
            | {
                ts: .host.timestamp,
                w:  ([$all[] | select(.pid as $p | $wl  | index($p)) | .consumption] | .[0]),
                a:  ([$all[] | select(.pid as $p | $adj | index($p)) | .consumption] | .[0]),
                s1: ([$all[] | select(.pid as $p | $s1  | index($p)) | .consumption] | .[0]),
                s2: ([$all[] | select(.pid as $p | $s2  | index($p)) | .consumption] | .[0]),
                wt: ([$all[] | select(.pid as $p | $wl  | index($p)) | .core_times.proportion] | .[0]),
                at: ([$all[] | select(.pid as $p | $adj | index($p)) | .core_times.proportion] | .[0]),
                s1t:([$all[] | select(.pid as $p | $s1  | index($p)) | .core_times.proportion] | .[0]),
                s2t:([$all[] | select(.pid as $p | $s2  | index($p)) | .core_times.proportion] | .[0])
              }
            | {
                timestamp: .ts,
                workload_consumption: .w,
                adjacent_consumption: .a,
                separate_1_consumption: .s1,
                separate_2_consumption: .s2,
                workload_core_times_proportions: .wt,
                adjacent_core_times_proportions: .at,
                separate_1_core_times_proportions: .s1t,
                separate_2_core_times_proportions: .s2t,
                sum_adjacent: (if .w != null and .a != null then .w + .a else null end),
                sum_separate: (if .s1 != null and .s2 != null then .s1 + .s2 else null end)
              }
            ' "$data_dir/energy.json" 2>/dev/null | sed '$!s/}$/},/g')]" > "$data_dir/consumers/${exp_num}.json"

        echo "  → consumers/${exp_num}.json ($(jq length "$data_dir/consumers/${exp_num}.json" 2>/dev/null || echo "0") records)"
    done
}

_init_dirs() {
    mkdir -p ./data/consumer ./data/socket ./data/host ./data/overhead

    echo "Cleaning up timestamp files and energy data..."
    > ./data/energy.json
    > ./data/workload_pids.txt
    > ./data/adjacent_pids.txt
    > ./data/separate_1_pids.txt
    > ./data/separate_2_pids.txt
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

_run_experiment() {
    local experiment_index=$1

    echo "=== SMT Experiment ${experiment_index} ==="

    for cpu in "${IDLE_CPU_ARRAY[@]}" "$SMT_WORKLOAD_CPU"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    # ── Pre-stress idle ─────────────────────────────────────────────────────────
    echo "  [1] Pre-stress idle (${SMT_PRE_STRESS}s)..."
    local TS_START
    TS_START=$(date +%s)
    sleep "${SMT_PRE_STRESS}"

    # ── Concurrent stressors on all four cores ────────────────────────────────
    echo "  [2] Stressors on CPU ${SMT_WORKLOAD_CPU} + ${ADJACENT_CPU} + ${SMT_SEPARATE_CPU_1} + ${SMT_SEPARATE_CPU_2} (${SETTLE}s)..."
    for cpu in "$SMT_WORKLOAD_CPU" "$ADJACENT_CPU" "$SMT_SEPARATE_CPU_1" "$SMT_SEPARATE_CPU_2"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done

    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( SETTLE ))s" --taskset "${SMT_WORKLOAD_CPU}" --cpu-method prime -q &
    _record_stressor_pid "workload_pids" "$SMT_WORKLOAD_CPU"
    local workload_pid=$!
    echo "Saved Workload PID: pid=$(tail -1 "./data/workload_pids.txt"), parent=$workload_pid"

    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( SETTLE ))s" --taskset "${ADJACENT_CPU}" --cpu-method prime -q &
    _record_stressor_pid "adjacent_pids" "$ADJACENT_CPU"
    local adjacent_pid=$!
    echo "Saved Adjacent PID: pid=$(tail -1 "./data/adjacent_pids.txt"), parent=$adjacent_pid"

    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( SETTLE ))s" --taskset "${SMT_SEPARATE_CPU_1}" --cpu-method prime -q &
    _record_stressor_pid "separate_1_pids" "$SMT_SEPARATE_CPU_1"
    local separate_1_pid=$!
    echo "Saved Separate 1 PID: pid=$(tail -1 "./data/separate_1_pids.txt"), parent=$separate_1_pid"

    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( SETTLE ))s" --taskset "${SMT_SEPARATE_CPU_2}" --cpu-method prime -q &
    _record_stressor_pid "separate_2_pids" "$SMT_SEPARATE_CPU_2"
    local separate_2_pid=$!
    echo "Saved Separate 2 PID: pid=$(tail -1 "./data/separate_2_pids.txt"), parent=$separate_2_pid"

    local TS_STRESSOR_START
    TS_STRESSOR_START=$(date +%s)

    sleep "$(( SETTLE ))"

    echo "  [3] Stopping stressors..."
    kill "$workload_pid" "$adjacent_pid" "$separate_1_pid" "$separate_2_pid" 2>/dev/null || true
    wait "$workload_pid" "$adjacent_pid" "$separate_1_pid" "$separate_2_pid" 2>/dev/null || true
    for cpu in "$SMT_WORKLOAD_CPU" "$ADJACENT_CPU" "$SMT_SEPARATE_CPU_1" "$SMT_SEPARATE_CPU_2"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
    local TS_STRESSOR_STOP
    TS_STRESSOR_STOP=$(date +%s)

    # ── Post-stress idle ───────────────────────────────────────────────────────
    echo "  [4] Post-stress idle (${SMT_POST_STRESS}s)..."
    sleep "${SMT_POST_STRESS}"
    local TS_END
    TS_END=$(date +%s)

    # ── Write timestamps CSV row ──────────────────────────────────────────────
    echo "${TS_START},${TS_STRESSOR_START},${TS_STRESSOR_STOP},${TS_END}" >> ./data/timestamps.csv

    echo "  SMT Experiment ${experiment_index} done."
}

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="smt/data/${SYSTEM}/${tag}"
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
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/cores_sum" \
        --metrics cores_sum,reference \
        --output "$data_dir/consumption_cores_sum.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true

    # PID-matched SWA/SWS consumer plot
    local consumers_dir="$data_dir/consumers"
    if [[ -d "$consumers_dir" ]] && ls "$consumers_dir"/*.json &>/dev/null 2>/dev/null; then
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$consumers_dir" \
            --metrics sum_adjacent,sum_separate,workload_consumption,adjacent_consumption,separate_1_consumption,separate_2_consumption \
            --output "$data_dir/experiment_results.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
}

_curate_graphs() {
    local tag=$1
    local src="smt/data/${SYSTEM}/${tag}"
    local dst="smt/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_socket.png consumption_consumer.png consumption_overhead.png consumption_core_domain.png experiment_results.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
    local idle_core="${IDLE_CPU_ARRAY[0]}"
    for metric in consumption; do
        local wl_plot="$src/cores/${SMT_WORKLOAD_CPU}/${metric}.png"
        [[ -f "$wl_plot" ]] && cp "$wl_plot" "${dst}/${metric}_core_${SMT_WORKLOAD_CPU}.png"
        local idle_plot="$src/cores/${idle_core}/${metric}.png"
        [[ -f "$idle_plot" ]] && cp "$idle_plot" "${dst}/${metric}_core_idle_${idle_core}.png"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="smt/data/${SYSTEM}/${tag}"
    local metrics_file="smt/results/${SYSTEM}/${tag}/metrics"
    [[ -d "$data_dir/consumer" ]] || return 0
    mkdir -p "smt/results/${SYSTEM}/${tag}"
    venv/bin/python scripts/report_error.py --data-dir "$data_dir" --input-dir "$data_dir/consumer" --metric all \
        > "$metrics_file" 2>&1 || true
    echo "  → Metrics saved to $metrics_file"
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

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
    echo "Usage: $0 <N>  or  $0 plot [plot-args]"
    exit 1
fi

_ensure_binaries

echo "Archiving existing data and results..."
_archive_all_existing "smt"

_check_governor
_check_isolcpus

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  SMT Validation — ${N} experiment(s) per tag, ${#TAGS[@]} tags"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload: ${SMT_WORKLOAD_CPU}  |  Adjacent: ${ADJACENT_CPU}  |  Separate 1: ${SMT_SEPARATE_CPU_1}  |  Separate 2: ${SMT_SEPARATE_CPU_2}"
echo "  Timings: PRE_STRESS=${SMT_PRE_STRESS}s  SETTLE=${SETTLE}s  POST_STRESS=${SMT_POST_STRESS}s  WARMUP=${WARMUP_DURATION}s"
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
    _init_dirs
    _warmup

    timeout=$(_compute_timeout)
    echo "Starting energy measurement tool (timeout=${timeout}s)..."
    ./bin/scaphandre -vvvv json -t "${timeout}" \
        --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    scaphandre_pid=$!
    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    sleep 2

    echo "start,stressor_start,stressor_stop,end" > ./data/timestamps.csv

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    echo "Waiting for scaphandre to finish..."
    wait "$scaphandre_pid" 2>/dev/null || true
    kill -0 "$scaphandre_pid" 2>/dev/null && kill -9 "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    _extract_smt_consumers

    local_data="smt/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in smt/results/${SYSTEM}/${tag}/"
done

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" smt/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./smt.sh plot [extra-args]"
