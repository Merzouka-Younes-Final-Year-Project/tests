#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCENARIO_DIR="$SCRIPT_DIR/validation/stable-mean-diff-freq"

source "$TOP_DIR/common.sh"

TAGS=(
    smartwatts
)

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
    _read_hw_freq "$WORKLOAD_CPU"

    [[ "$IRQ_CPU" =~ ^[0-9]+$ ]]     || { echo "ERROR: IRQ_CPU must be a single integer"; exit 1; }
    [[ "$WORKLOAD_CPU" =~ ^[0-9]+$ ]] || { echo "ERROR: WORKLOAD_CPU must be a single integer"; exit 1; }
    if [[ "$IRQ_CPU" == "$WORKLOAD_CPU" ]]; then
        echo "ERROR: IRQ_CPU ($IRQ_CPU) and WORKLOAD_CPU ($WORKLOAD_CPU) cannot be the same core."
        exit 1
    fi

    STRESS_DURATION=$(( OBSERVATION * 3 ))

    # Auto-detect SMT sibling of WORKLOAD_CPU
    local siblings
    siblings=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/topology/thread_siblings_list" 2>/dev/null || true)
    if [[ -z "$siblings" ]]; then
        echo "ERROR: Cannot read thread_siblings_list for CPU ${WORKLOAD_CPU}."
        exit 1
    fi
    ADJACENT_CPU=$(echo "$siblings" | tr ',' '\n' | grep -v "^${WORKLOAD_CPU}$" | head -1)
    if [[ -z "$ADJACENT_CPU" ]]; then
        echo "WARNING: CPU ${WORKLOAD_CPU} has no SMT sibling; using WORKLOAD_CPU as adjacent."
        ADJACENT_CPU="$WORKLOAD_CPU"
    fi

    _populate_online_cpus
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
    local per_exp=$(( PRE_STRESS + STRESS_DURATION + PRE_STRESS ))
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
    "$SCRIPT_DIR/cleanup.sh"
}

# ─── Experiment ───────────────────────────────────────────────────────────────

_init_dirs() {
    mkdir -p ./data
    chmod 777 ./data
    printf 'start,low1,high,low2,end\n' > ./data/timestamps.csv
    > ./data/tmp_pid.txt
    rm -rf ./extracted
}

_run_experiment() {
    local experiment_index=$1

    echo "=== Experiment ${experiment_index} ==="
    echo "  WORKLOAD_CPU=${WORKLOAD_CPU}  ADJACENT_CPU=${ADJACENT_CPU}"

    # Pre-stress idle baseline
    local TS_START
    TS_START=$(date +%s)
    echo "  [1/5] Pre-stress idle observation (${PRE_STRESS}s)..."
    sleep "${PRE_STRESS}"

    # Start stressor (runs through all 3 phases)
    echo "  [2/5] Launching stressor on CPU ${WORKLOAD_CPU}..."
    local TS_LOW1
    TS_LOW1=$(date +%s)
    taskset -c 0 \
        ./stress-ng \
        -c 1 -t "$(( STRESS_DURATION + 5 ))s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_ppid=$!
    _record_stressor_pid "tmp_pid" "${WORKLOAD_CPU}"
    local stress_pid
    stress_pid=$(tail -1 "./data/tmp_pid.txt")

    # Phase 1 — Low: all cores at HW_FREQ_MIN_MHZ
    echo "  [3/5] Low phase: all cores → ${HW_FREQ_MIN_MHZ} MHz (${OBSERVATION}s)..."
    _set_all_freq "$HW_FREQ_MIN_MHZ"
    _pin_irqs
    sleep "${OBSERVATION}"

    # Phase 2 — High: wl+adjacent stay min, others → max
    echo "  [4/5] High phase: WL+ADJ → ${HW_FREQ_MIN_MHZ} MHz, others → ${HW_FREQ_MAX_MHZ} MHz (${OBSERVATION}s)..."
    local TS_HIGH
    TS_HIGH=$(date +%s)
    _set_freq_except "$HW_FREQ_MAX_MHZ" "$WORKLOAD_CPU" "$ADJACENT_CPU"
    sleep "${OBSERVATION}"

    # Phase 3 — Low: all cores back to HW_FREQ_MIN_MHZ
    echo "  [5/5] Low phase: all cores → ${HW_FREQ_MIN_MHZ} MHz (${OBSERVATION}s)..."
    local TS_LOW2
    TS_LOW2=$(date +%s)
    _set_all_freq "$HW_FREQ_MIN_MHZ"
    sleep "${OBSERVATION}"

    # Stop stressor
    # kill "$stress_pid" "$stress_ppid" 2>/dev/null || true
    wait "$stress_pid" 2>/dev/null || true
    wait "$stress_ppid" 2>/dev/null || true
    _reset_irqs
    local TS_END
    TS_END=$(date +%s)

    printf '%s,%s,%s,%s,%s\n' \
        "$TS_START" "$TS_LOW1" "$TS_HIGH" "$TS_LOW2" "$TS_END" \
        >> ./data/timestamps.csv

    echo "  Experiment ${experiment_index} done."
}

# ─── Plotting ─────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="$SCENARIO_DIR/data/${SYSTEM}/${tag}"
    [[ -d "$data_dir/extracted" ]] || { echo "  No extracted data for $tag, skipping plots."; return; }
    local extracted="$data_dir/extracted"

    echo "  Plotting $tag..."

    for metric_dir in host consumer; do
        [[ -d "$extracted/$metric_dir" ]] || continue
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
            --data-dir "$data_dir" \
            --input-dir "$extracted/$metric_dir" \
            --metrics consumption \
            --y-label "Power (W)" \
            --output "$extracted/consumption_${metric_dir}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done

    if [[ -d "$extracted/rapl" ]]; then
        "$TOP_DIR/venv/bin/python" "$TOP_DIR/scripts/plot.py" \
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
    local src="$SCENARIO_DIR/data/${SYSTEM}/${tag}"
    local dst="$SCENARIO_DIR/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_consumer.png consumption_rapl.png; do
        [[ -f "$src/extracted/$f" ]] && cp "$src/extracted/$f" "$dst/$f"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="$SCENARIO_DIR/data/${SYSTEM}/${tag}"
    local extracted="$data_dir/extracted"
    local metrics_file="$SCENARIO_DIR/results/${SYSTEM}/${tag}/metrics"
    [[ -d "$extracted/consumer" ]] || return 0
    mkdir -p "$SCENARIO_DIR/results/${SYSTEM}/${tag}"

    echo "  Computing per-experiment statistics..."
    {
        echo "=== Consumer Statistics ==="
        for f in "$extracted/consumer"/*.json; do
            [[ -f "$f" ]] || continue
            exp=$(basename "$f" .json)
            n=$(jq 'length' "$f" 2>/dev/null || echo 0)
            mean=$(jq '[.[].consumption] | if length > 0 then add / length else 0 end' "$f" 2>/dev/null || echo 0)
            echo "  Experiment $exp: $n records, mean=${mean} W"
        done
        echo ""
        echo "=== Host Statistics ==="
        for f in "$extracted/host"/*.json; do
            [[ -f "$f" ]] || continue
            exp=$(basename "$f" .json)
            n=$(jq 'length' "$f" 2>/dev/null || echo 0)
            mean=$(jq '[.[].consumption] | if length > 0 then add / length else 0 end' "$f" 2>/dev/null || echo 0)
            echo "  Experiment $exp: $n records, mean=${mean} W"
        done
    } > "$metrics_file" 2>&1 || true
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

echo "Archiving existing data and results..."
_archive_all_existing "$SCENARIO_DIR"

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  SmartWatts Attribution Experiment — ${N} experiment(s), ${#TAGS[@]} tag(s)"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}  |  Adjacent: ${ADJACENT_CPU}"
echo "  Frequency range: ${HW_FREQ_MIN_MHZ}–${HW_FREQ_MAX_MHZ} MHz"
echo "  Timings: PRE_STRESS=${PRE_STRESS}s  OBSERVATION=${OBSERVATION}s  STRESS_DUR=${STRESS_DURATION}s  WARMUP=${WARMUP_DURATION}s"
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

    echo "Extracting SmartWatts data..."
    "$SCRIPT_DIR/extract.sh"

    _restore_noise

    local_data="$SCENARIO_DIR/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"
    if [[ -d ./extracted ]]; then
        cp -r ./extracted "$local_data/extracted"
        rm -rf ./extracted
    fi

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in $SCENARIO_DIR/results/${SYSTEM}/${tag}/"
done

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" "$SCENARIO_DIR/"

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./smartwatts/validation/stable-mean-diff-freq.sh plot [extra-args]"
