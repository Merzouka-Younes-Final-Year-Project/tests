#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# dvfs.sh — DVFS frequency sweep experiments
#
# Usage:
#   ./dvfs.sh <N>          Run N experiments per tag (full pipeline)
#   ./dvfs.sh plot [ARGS]  Re-generate + curate plots only
#
# Required .env variables:
#   SYSTEM         — hardware identifier, used in output paths
#   WORKLOAD_CPU   — core index of stressor
#   IDLE_CPUS      — idle CPU list
#   IRQ_CPU        — IRQ sink CPU
#
# Timing variables (set in .env, defaults below):
#   PRE_STRESS        — idle before stressor starts (default: 30)
#   POST_STRESS       — idle after stressor stops (default: 30)
#   SETTLE_DURATION   — settling between freq steps (default: 60)
#   WARMUP_DURATION   — warm-up before experiments (default: 300)
#   DVFS_STEPS        — number of frequency steps (default: 4)
#   TARGET_CPU       — core whose frequency sweeps down (default: first idle core)
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

# ── DVFS-specific defaults (override common.sh) ──────────────────────────────
PRE_STRESS=30
POST_STRESS=30
SETTLE_DURATION=60
DVFS_STEPS=4

TAGS=(
    v_propo_preserving_delta_of_delta
)

RESERVED_BIN_NAMES=(scaphandre scaphandre.bak v1 v2)

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found."; exit 1; }
    source "$env_file"
    for var in SYSTEM WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done
    _parse_idle_cpus
    TARGET_CPU="${TARGET_CPU:-${IDLE_CPU_ARRAY[0]}}"
    _compute_masks
    _read_hw_freq "$WORKLOAD_CPU"
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    local per_experiment=$(( PRE_STRESS + (DVFS_STEPS - 1) * SETTLE_DURATION + POST_STRESS ))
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

    local orig_branch orig_commit
    orig_commit=$(git -C "$scaphandre_dir" rev-parse HEAD)
    orig_branch=$(git -C "$scaphandre_dir" symbolic-ref --short HEAD 2>/dev/null || echo "")

    _restore_scaphandre_repo() {
        if [[ -n "$orig_branch" ]]; then
            git -C "$scaphandre_dir" checkout "$orig_branch" 2>/dev/null || true
        else
            git -C "$scaphandre_dir" checkout "$orig_commit" 2>/dev/null || true
        fi
    }
    trap _restore_scaphandre_repo EXIT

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
    _restore_scaphandre_repo
}

_init_dirs() {
    mkdir -p ./data/consumer ./data/socket ./data/host ./data/overhead
    > ./data/energy.json
    rm -f ./data/socket/*.json ./data/consumer/*.json ./data/host/*.json ./data/overhead/*.json 2>/dev/null || true
}

_run_experiment() {
    local experiment_index=$1

    echo "=== DVFS Experiment ${experiment_index} ==="

    # Enable C-states on all idle cores
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done

    # ── Window 0: pre-stressor idle baseline
    local TS_START
    TS_START=$(date +%s)
    echo "  [1] Pre-stress idle (${PRE_STRESS}s)..."
    sleep "${PRE_STRESS}"

    # ── Read frequency bounds
    local wl_min_freq wl_max_freq
    wl_min_freq=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/scaling_min_freq")
    wl_max_freq=$(cat "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/scaling_max_freq")

    local tgt_min_freq tgt_max_freq
    tgt_min_freq=$(cat "/sys/devices/system/cpu/cpu${TARGET_CPU}/cpufreq/scaling_min_freq")
    tgt_max_freq=$(cat "/sys/devices/system/cpu/cpu${TARGET_CPU}/cpufreq/scaling_max_freq")

    # ── Launch stressor
    echo "  [2] Launching stressor on CPU ${WORKLOAD_CPU}..."
    local TS_STRESSOR
    TS_STRESSOR=$(date +%s)
    local stress_duration=$(( PRE_STRESS + DVFS_STEPS * SETTLE_DURATION + POST_STRESS + 10 ))
    taskset -c "${WORKLOAD_CPU}" \
        ./stress-ng \
        -c 1 -t "${stress_duration}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q &
    local stress_pid=$!

    # ── Set initial frequencies
    echo userspace | sudo tee "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/scaling_governor" >/dev/null
    echo "$wl_min_freq" | sudo tee "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/scaling_setspeed" >/dev/null

    cpupower -c "$TARGET_CPU" idle-set -D 0 2>/dev/null || true
    echo userspace | sudo tee "/sys/devices/system/cpu/cpu${TARGET_CPU}/cpufreq/scaling_governor" >/dev/null
    echo "$tgt_max_freq" | sudo tee "/sys/devices/system/cpu/cpu${TARGET_CPU}/cpufreq/scaling_setspeed" >/dev/null

    echo "  Initial: WL=${wl_min_freq} kHz, TGT=${tgt_max_freq} kHz"

    # ── Calculate step sizes (in kHz)
    local wl_step tgt_step
    wl_step=$(( (wl_max_freq - wl_min_freq) / DVFS_STEPS ))
    tgt_step=$(( (tgt_max_freq - tgt_min_freq) / DVFS_STEPS ))

    # ── Build timestamps list
    local timestamps=("$TS_START" "$TS_STRESSOR")

    # ── Sweep through steps
    for (( step=1; step<=DVFS_STEPS; step++ )); do
        local wl_freq=$(( wl_min_freq + step * wl_step ))
        local tgt_freq=$(( tgt_max_freq - step * tgt_step ))

        (( wl_freq > wl_max_freq )) && wl_freq=$wl_max_freq
        (( tgt_freq < tgt_min_freq )) && tgt_freq=$tgt_min_freq

        echo "  [3.${step}] Step ${step}/${DVFS_STEPS}: WL=${wl_freq} kHz, TGT=${tgt_freq} kHz"

        echo "$wl_freq" | sudo tee "/sys/devices/system/cpu/cpu${WORKLOAD_CPU}/cpufreq/scaling_setspeed" >/dev/null
        echo "$tgt_freq" | sudo tee "/sys/devices/system/cpu/cpu${TARGET_CPU}/cpufreq/scaling_setspeed" >/dev/null

        local ts
        ts=$(date +%s)
        timestamps+=("$ts")

        (( step < DVFS_STEPS )) && sleep "${SETTLE_DURATION}"
    done

    # ── Stop stressor
    echo "  [4] Stopping stressor..."
    kill "$stress_pid" 2>/dev/null || true
    wait "$stress_pid" 2>/dev/null || true
    local TS_STOP
    TS_STOP=$(date +%s)
    timestamps+=("$TS_STOP")

    # ── Post-stress idle
    echo "  [5] Post-stress idle (${POST_STRESS}s)..."
    sleep "${POST_STRESS}"
    local TS_END
    TS_END=$(date +%s)
    timestamps+=("$TS_END")

    # ── Re-enable C-states on target core
    cpupower -c "$TARGET_CPU" idle-set --enable-all 2>/dev/null || true

    # ── Write timestamps CSV row
    local IFS=','
    echo "${timestamps[*]}" >> ./data/timestamps.csv

    echo "  DVFS Experiment ${experiment_index} done."
}

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="dvfs/data/${SYSTEM}/${tag}"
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
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/expected" \
        --metrics expected,consumption \
        --output "$data_dir/consumption_expected.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    for core_dir in "$data_dir/cores/"/*/; do
        [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics consumption \
            --output "$core_dir/consumption.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics proportion \
            --output "$core_dir/proportion.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics coefficient \
            --output "$core_dir/coefficient.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics coefficient_diff,power_change_microwatts \
            --output "$core_dir/coef_diff_vs_power_change.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics proportion_ratio \
            --y-label "Ratio" \
            --output "$core_dir/proportion_ratio.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/cores/agg" \
        --metrics avg_proportion_ratio \
        --y-label "Ratio" \
        --output "$data_dir/cores/agg/avg_proportion_ratio.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/cores_sum" \
        --metrics cores_sum,reference \
        --output "$data_dir/consumption_cores_sum.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
}

_curate_graphs() {
    local tag=$1
    local src="dvfs/data/${SYSTEM}/${tag}"
    local dst="dvfs/results/${SYSTEM}/${tag}"
    mkdir -p "$dst"
    for f in consumption_host.png consumption_socket.png consumption_consumer.png consumption_overhead.png consumption_expected.png consumption_core_domain.png; do
        [[ -f "$src/$f" ]] && cp "$src/$f" "$dst/$f"
    done
    local agg_plot="$src/cores/agg/avg_proportion_ratio.png"
    [[ -f "$agg_plot" ]] && cp "$agg_plot" "$dst/avg_proportion_ratio.png"
    local idle_core="${IDLE_CPU_ARRAY[0]}"

    for metric in consumption; do
        local wl_plot="$src/cores/${WORKLOAD_CPU}/${metric}.png"
        [[ -f "$wl_plot" ]] && cp "$wl_plot" "${dst}/${metric}_core_${WORKLOAD_CPU}.png"
        local idle_plot="$src/cores/${idle_core}/${metric}.png"
        [[ -f "$idle_plot" ]] && cp "$idle_plot" "${dst}/${metric}_core_idle_${idle_core}.png"
    done

    for metric in coefficient coef_diff_vs_power_change; do
        local wl_plot="$src/cores/${WORKLOAD_CPU}/${metric}.png"
        [[ -f "$wl_plot" ]] && cp "$wl_plot" "${dst}/${metric}_core_${WORKLOAD_CPU}.png"
    done
}

_report_metrics() {
    local tag=$1
    local data_dir="dvfs/data/${SYSTEM}/${tag}"
    local metrics_file="dvfs/results/${SYSTEM}/${tag}/metrics"
    [[ -d "$data_dir/consumer" ]] || return 0
    mkdir -p "dvfs/results/${SYSTEM}/${tag}"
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
_archive_all_existing "dvfs"

_check_governor
_check_isolcpus

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  DVFS Evaluation — ${N} experiment(s) per tag, ${#TAGS[@]} tags"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}  |  Target Core: ${TARGET_CPU}"
echo "  Timings: PRE_STRESS=${PRE_STRESS}s  SETTLE=${SETTLE_DURATION}s  POST_STRESS=${POST_STRESS}s  WARMUP=${WARMUP_DURATION}s  STEPS=${DVFS_STEPS}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

[[ -f bin/scaphandre ]] && cp bin/scaphandre bin/scaphandre.bak

_restore_bin() {
    if [[ -f bin/scaphandre.bak ]]; then
        mv bin/scaphandre.bak bin/scaphandre
    fi
}
trap _restore_bin EXIT

# Build timestamps header dynamically from DVFS_STEPS
_ts_header="start,stressor"
for (( s=1; s<=DVFS_STEPS; s++ )); do
    _ts_header+=",step_${s}"
done
_ts_header+=",stopped,end"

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

    echo "Starting energy measurement tool..."
    ./bin/scaphandre -vvvv json --process-regex "^stress-ng.+|scaphandre" --file ./data/energy.json 2>tmp &
    scaphandre_pid=$!
    echo "Scaphandre PID ${scaphandre_pid}. Initializing 2s..."
    sleep 2

    echo "$_ts_header" > ./data/timestamps.csv

    for i in $(seq 1 "$N"); do
        _run_experiment "$i"
    done

    echo "Stopping energy measurement tool..."
    kill "$scaphandre_pid" 2>/dev/null || true
    wait "$scaphandre_pid" 2>/dev/null || true

    echo "Extracting..."
    ./extract.sh

    local_data="dvfs/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"

    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _restore_noise

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in dvfs/results/${SYSTEM}/${tag}/"
done

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" dvfs/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./dvfs.sh plot [extra-args]"
