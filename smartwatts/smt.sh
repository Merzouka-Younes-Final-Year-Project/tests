#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# smt.sh — SMT validation experiments for SmartWatts
#
# Runs 4 concurrent stressors on SMTWORKLOAD_CPU, ADJACENT_CPU (SMT sibling),
# and 2 separate physical cores, then extracts per-process consumption from
# SmartWatts cgroup-tracked CSVs (not PID-based).
#
# Usage:
#   ./smartwatts/smt.sh <N>          Run N experiments per tag (full pipeline)
#   ./smartwatts/smt.sh plot [ARGS]  Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM            — hardware identifier, used in output paths
#   WORKLOAD_CPU      — fallback default
#   IDLE_CPUS         — idle CPU list
#   IRQ_CPU           — IRQ sink CPU
#
# Optional .env variables (defaults to WORKLOAD_CPU / TARGET_CPU):
#   SMT_WORKLOAD_CPU   — CPU for the workload stressor
#   SMT_SEPARATE_CPU_1 — first separate physical core
#   SMT_SEPARATE_CPU_2 — second separate physical core
#
# Timing variables (set in .env, defaults below):
#   SMT_PRE_STRESS    — idle before/after stress (default: 30)
#   SMT_POST_STRESS   — idle after stress (default: 30)
#   SETTLE            — concurrent stress duration (default: 60)
#
# ADJACENT_CPU is auto-detected from thread_siblings_list of SMT_WORKLOAD_CPU.
# Both separate cores must be on distinct physical cores and differ from
# ADJACENT_CPU and each other.
# ─────────────────────────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$TOP_DIR/common.sh"

# ── SMT-specific defaults ────────────────────────────────────────────────────
SMT_PRE_STRESS=30
SMT_POST_STRESS=30
SETTLE=60

readonly ESSENTIAL_CGROUPS=(
    init.scope
    system.slice
    user.slice
    # stress-ng.slice must never be frozen: docker leaves it behind after each
    # run, and freezing it freezes every new stress-ng container at birth
    # (see _cleanup_stress_cgroup in common.sh).
    stress-ng.slice
)

readonly TAGS=(
    smartwatts
)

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
    local per_tag=$(( n * per_experiment ))
    echo $(( num_tags * per_tag / 60 ))
}

# ─── SmartWatts lifecycle ────────────────────────────────────────────────────

_start_smartwatts() {
    echo "Starting SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" up -d
    sleep 20
}

_stop_smartwatts() {
    echo "Stopping SmartWatts stack..."
    docker compose -f "$SCRIPT_DIR/docker-compose-${SYSTEM}.yaml" down || true
}

_clean_smartwatts_data() {
    "$SCRIPT_DIR/cleanup.sh"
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
        echo 1 | tee "$cg" || true
    done
}

_thaw_cgroups() {
    echo "Thawing cgroups..."
    for cg in /sys/fs/cgroup/*/cgroup.freeze; do
        echo 0 | sudo tee "$cg" > /dev/null 2>&1 || true
    done
}

# ─── Experiment ────────────────────────────────────────────────────────────────

_init_dirs() {
    mkdir -p ./data
    chmod 777 ./data

    > ./data/timestamps.csv
    > ./data/workload_pids.txt
    > ./data/adjacent_pids.txt
    > ./data/separate_1_pids.txt
    > ./data/separate_2_pids.txt
    > ./data/workload_cgroup.txt
    > ./data/adjacent_cgroup.txt
    > ./data/separate_1_cgroup.txt
    > ./data/separate_2_cgroup.txt
    rm -f ./data/consumers/*.json 2>/dev/null || true
    mkdir -p ./data/consumers
}

_find_stressor_child() {
    local parent_pid=$1
    local child_pid=""
    local retry
    for retry in $(seq 1 30); do
        child_pid=$(pgrep -P "$parent_pid" 2>/dev/null || true)
        [[ -n "$child_pid" ]] && break
        sleep 0.1
    done
    echo "$child_pid"
}

_record_stressor_cgroup() {
    local file=$1 parent_pid=$2
    local child_pid
    child_pid=$(_find_stressor_child "$parent_pid")
    if [[ -n "$child_pid" ]]; then
        local cgroup_path scope
        cgroup_path=$(awk -F: '/^[0-9]+:/ {print $3}' "/proc/$child_pid/cgroup" 2>/dev/null | head -1 || echo "")
        scope=$(basename "$cgroup_path")
        echo "$scope" >> "./data/${file}"
        echo "    Cgroup scope: $scope"
    else
        echo "    WARNING: Could not find stressor child PID for parent $parent_pid"
        echo "" >> "./data/${file}"
    fi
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
    local workload_ppid=$!
    sleep 0.5
    _record_stressor_cgroup "workload_cgroup.txt" "$workload_ppid"
    _record_stressor_pid "workload_pids" "$SMT_WORKLOAD_CPU"
    local workload_pid
    workload_pid=$(tail -1 "./data/workload_pids.txt")

    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( SETTLE ))s" --taskset "${ADJACENT_CPU}" --cpu-method prime -q &
    local adjacent_ppid=$!
    sleep 0.3
    _record_stressor_cgroup "adjacent_cgroup.txt" "$adjacent_ppid"
    _record_stressor_pid "adjacent_pids" "$ADJACENT_CPU"
    local adjacent_pid
    adjacent_pid=$(tail -1 "./data/adjacent_pids.txt")

    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( SETTLE ))s" --taskset "${SMT_SEPARATE_CPU_1}" --cpu-method prime -q &
    local separate_1_ppid=$!
    sleep 0.3
    _record_stressor_cgroup "separate_1_cgroup.txt" "$separate_1_ppid"
    _record_stressor_pid "separate_1_pids" "$SMT_SEPARATE_CPU_1"
    local separate_1_pid
    separate_1_pid=$(tail -1 "./data/separate_1_pids.txt")

    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( SETTLE ))s" --taskset "${SMT_SEPARATE_CPU_2}" --cpu-method prime -q &
    local separate_2_ppid=$!
    sleep 0.3
    _record_stressor_cgroup "separate_2_cgroup.txt" "$separate_2_ppid"
    _record_stressor_pid "separate_2_pids" "$SMT_SEPARATE_CPU_2"
    local separate_2_pid
    separate_2_pid=$(tail -1 "./data/separate_2_pids.txt")

    local TS_STRESSOR_START
    TS_STRESSOR_START=$(date +%s)

    sleep "$(( SETTLE ))"

    echo "  [3] Stopping stressors..."
    kill "$workload_pid" "$workload_ppid" \
         "$adjacent_pid" "$adjacent_ppid" \
         "$separate_1_pid" "$separate_1_ppid" \
         "$separate_2_pid" "$separate_2_ppid" 2>/dev/null || true
    wait "$workload_pid" "$workload_ppid" \
         "$adjacent_pid" "$adjacent_ppid" \
         "$separate_1_pid" "$separate_1_ppid" \
         "$separate_2_pid" "$separate_2_ppid" 2>/dev/null || true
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

    echo "${TS_START},${TS_STRESSOR_START},${TS_STRESSOR_STOP},${TS_END}" >> ./data/timestamps.csv

    echo "  SMT Experiment ${experiment_index} done."
}

# ─── Extraction (cgroup-matched) ─────────────────────────────────────────────

_extract_smt_consumers() {
    local smartwatts_data_dir="$SCRIPT_DIR/data"

    echo "Extracting SMT consumers from SmartWatts CSVs..."

    # Read start timestamps (skip header)
    local start_ts=()
    while IFS= read -r ts; do
        [[ -n "$ts" ]] && start_ts+=("$ts")
    done < <(awk -F, 'NR>1 {print $1}' ./data/timestamps.csv)
    local n=${#start_ts[@]}
    [[ $n -eq 0 ]] && return

    # Read cgroup scope names for each stressor
    local wl_scopes adj_scopes s1_scopes s2_scopes
    mapfile -t wl_scopes  < ./data/workload_cgroup.txt
    mapfile -t adj_scopes < ./data/adjacent_cgroup.txt
    mapfile -t s1_scopes  < ./data/separate_1_cgroup.txt
    mapfile -t s2_scopes  < ./data/separate_2_cgroup.txt

    # Resolve a cgroup scope to a SmartWatts PowerReport.csv path
    _resolve_csv() {
        local scope=$1
        [[ -z "$scope" ]] && return 1
        local csv
        csv=$(find "$smartwatts_data_dir" -path "*/stress.slice/stress-ng.slice/$scope/PowerReport.csv" -print -quit 2>/dev/null || true)
        if [[ -z "$csv" || ! -f "$csv" ]]; then
            return 1
        fi
        echo "$csv"
        return 0
    }

    # Extract mean consumption from a CSV within a time window
    _mean_consumption() {
        local csv=$1 start=$2 end=$3
        local start_ms=$(( start * 1000 ))
        local end_ms=$(( end * 1000 ))
        awk -F, -v sm="$start_ms" -v em="$end_ms" '
        NR == 1 {
            for (i = 1; i <= NF; i++) {
                if ($i == "timestamp") tsc = i
                if ($i == "power") valc = i
            }
            next
        }
        {
            ts = $tsc + 0
            if (ts >= sm && ts < em) {
                sum += $valc
                count++
            }
        }
        END {
            if (count > 0) printf "%.6f", sum / count
            else print "null"
        }
        ' "$csv"
    }

    for i in $(seq 0 $((n - 1))); do
        local exp_num=$(( i + 1 ))
        local start="${start_ts[$i]}"
        local end
        if [[ $((i + 1)) -lt $n ]]; then
            end="${start_ts[$((i + 1))]}"
        else
            end=9999999999
        fi

        local wl_csv adj_csv s1_csv s2_csv
        wl_csv=$(_resolve_csv "${wl_scopes[$i]:-}") || true
        adj_csv=$(_resolve_csv "${adj_scopes[$i]:-}") || true
        s1_csv=$(_resolve_csv "${s1_scopes[$i]:-}") || true
        s2_csv=$(_resolve_csv "${s2_scopes[$i]:-}") || true

        local wl_val adj_val s1_val s2_val
        wl_val=$( [[ -n "$wl_csv" ]] && _mean_consumption "$wl_csv" "$start" "$end" || echo "null" )
        adj_val=$( [[ -n "$adj_csv" ]] && _mean_consumption "$adj_csv" "$start" "$end" || echo "null" )
        s1_val=$(  [[ -n "$s1_csv" ]]  && _mean_consumption "$s1_csv" "$start" "$end" || echo "null" )
        s2_val=$(  [[ -n "$s2_csv" ]]  && _mean_consumption "$s2_csv" "$start" "$end" || echo "null" )

        cat > "./data/consumers/${exp_num}.json" <<EOF
{
  "timestamp": $start,
  "workload_consumption": $wl_val,
  "adjacent_consumption": $adj_val,
  "separate_1_consumption": $s1_val,
  "separate_2_consumption": $s2_val,
  "sum_adjacent": $( [[ "$wl_val" != "null" && "$adj_val" != "null" ]] && echo "($wl_val + $adj_val)" | bc 2>/dev/null || echo null ),
  "sum_separate":  $( [[ "$s1_val" != "null" && "$s2_val" != "null" ]] && echo "($s1_val + $s2_val)" | bc 2>/dev/null || echo null )
}
EOF

        echo "  → consumers/${exp_num}.json"
    done
}

# ─── Plotting ──────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="$SCRIPT_DIR/smt/data/${SYSTEM}/${tag}"
    [[ -d "$data_dir" ]] || { echo "  No data for $tag, skipping plots."; return; }
    echo "  Plotting $tag..."

    local extracted="$data_dir/extracted"
    if [[ -d "$extracted/host" ]]; then
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/host" \
            --metrics consumption \
            --output "$data_dir/consumption_host.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
    if [[ -d "$extracted/consumer" ]]; then
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/consumer" \
            --metrics consumption \
            --output "$data_dir/consumption_consumer.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi

    local consumers_dir="$data_dir/consumers"
    if [[ -d "$consumers_dir" ]] && ls "$consumers_dir"/*.json &>/dev/null 2>/dev/null; then
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$consumers_dir" \
            --metrics sum_adjacent,sum_separate,workload_consumption,adjacent_consumption,separate_1_consumption,separate_2_consumption \
            --output "$data_dir/experiment_results.png" \
            --y-label "Power (W)" \
            "${extra_args[@]+"${extra_args[@]}"}"
    fi
}

_curate_graphs() {
    local tag=$1
    local src="$SCRIPT_DIR/smt/data/${SYSTEM}/${tag}"
    local dst="$SCRIPT_DIR/smt/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_consumer.png experiment_results.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

if [[ "${1:-}" == "plot" ]]; then
    shift
    for tag in "${TAGS[@]}"; do
        _run_tag_plots "$tag" "$@"
        _curate_graphs "$tag"
    done
    exit 0
fi

N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 <N>  or  $0 plot [plot-args]"
    exit 1
fi

echo "Archiving existing data and results..."
_archive_all_existing "$SCRIPT_DIR/smt"

_check_governor
_check_isolcpus

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  SMT Validation (SmartWatts) — ${N} experiment(s), ${#TAGS[@]} tag(s)"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload: ${SMT_WORKLOAD_CPU}  |  Adjacent: ${ADJACENT_CPU}  |  Separate 1: ${SMT_SEPARATE_CPU_1}  |  Separate 2: ${SMT_SEPARATE_CPU_2}"
echo "  Timings: PRE_STRESS=${SMT_PRE_STRESS}s  SETTLE=${SETTLE}s  POST_STRESS=${SMT_POST_STRESS}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

for tag in "${TAGS[@]}"; do
    echo "════════════════════════════════════════════════════"
    echo "  TAG: $tag"
    echo "════════════════════════════════════════════════════"

    sudo -v
    _cleanup_stress_cgroup
    _reduce_noise
    _freeze_cgroups
    _init_dirs
    _clean_smartwatts_data
    _start_smartwatts

    echo "start,stressor_start,stressor_stop,end" > ./data/timestamps.csv

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    _stop_smartwatts

    echo "Extracting SmartWatts data..."
    "$SCRIPT_DIR/extract.sh"

    _extract_smt_consumers

    local_data="$SCRIPT_DIR/smt/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"
    if [[ -d ./extracted ]]; then
        cp -r ./extracted "$local_data/extracted"
        rm -rf ./extracted
    fi
    "$TOP_DIR/cleanup.sh"

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _thaw_cgroups
    _cleanup_stress_cgroup
    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in $SCRIPT_DIR/smt/results/${SYSTEM}/${tag}/"
done

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" "$SCRIPT_DIR/smt/"

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./smartwatts/smt.sh plot [extra-args]"
