#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# formula.sh — Evaluate multiple Scaphandre formula tags
#
# Usage:
#   ./formula.sh <N>          Run N experiments per tag (full pipeline)
#   ./formula.sh plot [ARGS]  Re-generate + curate plots only
#
# Required .env variables (in addition to those required by test.sh):
#   SYSTEM         — hardware identifier, used in output paths
#   WORKLOAD_CPU   — core index of stressor (for curated core plot)
#   IDLE_CPUS      — idle CPU list (consumed by test.sh)
#   IRQ_CPU        — IRQ sink CPU (consumed by test.sh)
# ─────────────────────────────────────────────────────────────────────────────

# Timing defaults (mirror test.sh; overridden by .env)
PRE_STRESS=60
OBSERVATION=60
WARMUP_DURATION=300

TAGS=(
    # v_ipc
    # v_aperf
    # v_inst
    # v_aperf_div_mperf
    # v_aperf_aperf_div_mperf
    # v_ipc_aperf_aperf_div_mperf
    # v_inst_aperf_aperf_div_mperf
    # v_active_ipc_aperf_aperf_div_mperf
    # v_enhanced_ipc_aperf_aperf_div_mperf
    # v_activation
    # v_coef_proportion
    # v_delta_of_delta
    # v_corrected_delta_of_delta
    # v_host_constrained_observer
    # v_pid
    # v_socket_validated_delta_of_delta
    # v_recalibrated_delta_of_delta
    # v_muffled_delta_of_delta
    # v_propo_preserving_delta_of_delta
    v_test
)

# ── Reserved bin/ names that formula.sh must never overwrite ─────────────────
RESERVED_BIN_NAMES=(scaphandre scaphandre.bak v1 v2)

# ─── Load .env ────────────────────────────────────────────────────────────────

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found."; exit 1; }
    # shellcheck source=/dev/null
    source "$env_file"
    for var in SYSTEM WORKLOAD_CPU IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var is not set in .env"; exit 1; }
    done
    STRESS_DURATION=$(( OBSERVATION * 3 ))

    # Parse IDLE_CPUS into array (same logic as test.sh)
    IDLE_CPU_ARRAY=()
    IFS=',' read -ra _raw_idle <<< "$IDLE_CPUS"
    for _token in "${_raw_idle[@]}"; do
        if [[ "$_token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            for (( _c=${BASH_REMATCH[1]}; _c<=${BASH_REMATCH[2]}; _c++ )); do
                IDLE_CPU_ARRAY+=("$_c")
            done
        elif [[ "$_token" =~ ^[0-9]+$ ]]; then
            IDLE_CPU_ARRAY+=("$_token")
        fi
    done
}

_estimate_minutes() {
    local n=$1 num_tags=${#TAGS[@]}
    # Per tag: warmup + N*(PRE_STRESS + STRESS_DURATION + PRE_STRESS)
    local per_tag=$(( WARMUP_DURATION + n * (PRE_STRESS + STRESS_DURATION + PRE_STRESS) ))
    echo $(( num_tags * per_tag / 60 ))
}

# ─── Safety guard ─────────────────────────────────────────────────────────────

_is_reserved() {
    local name=$1
    for r in "${RESERVED_BIN_NAMES[@]}"; do
        [[ "$name" == "$r" ]] && return 0
    done
    return 1
}

# ─── Compilation ──────────────────────────────────────────────────────────────

_ensure_binaries() {
    local scaphandre_dir="../../scaphandre"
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

# ─── Plotting ─────────────────────────────────────────────────────────────────

_run_tag_plots() {
    local tag=$1
    shift
    local extra_args=("$@")
    local data_dir="formula/data/${SYSTEM}/${tag}"
    [[ -d "$data_dir" ]] || { echo "  No data for $tag, skipping plots."; return; }
    echo "  Plotting $tag..."
    for metric in socket host; do
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/$metric" \
            --metrics consumption,activation,idle,background \
            --output "$data_dir/consumption_${metric}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/socket" \
        --metrics core_domain_consumption,core_domain_background \
        --output "$data_dir/consumption_core_domain.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
    for metric in consumer overhead; do
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$data_dir/$metric" \
            --metrics consumption \
            --output "$data_dir/consumption_${metric}.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/expected" \
        --metrics expected,consumption \
        --output "$data_dir/consumption_expected.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    for core_dir in "$data_dir/cores/"/*/; do
        [[ -d "$core_dir" && "$core_dir" != "agg" ]] || continue
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics consumption \
            --output "$core_dir/consumption.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics proportion \
            --output "$core_dir/proportion.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics coefficient \
            --output "$core_dir/coefficient.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics coefficient_diff,power_change_microwatts \
            --output "$core_dir/coef_diff_vs_power_change.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
        venv/bin/python ../scripts/plot.py \
            --data-dir "$data_dir" \
            --input-dir "$core_dir" \
            --metrics proportion_ratio \
            --y-label "Ratio" \
            --output "$core_dir/proportion_ratio.png" \
            "${extra_args[@]+"${extra_args[@]}"}"
    done
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/cores/agg" \
        --metrics avg_proportion_ratio \
        --y-label "Ratio" \
        --output "$data_dir/cores/agg/avg_proportion_ratio.png" \
        "${extra_args[@]+"${extra_args[@]}"}"
    venv/bin/python ../scripts/plot.py \
        --data-dir "$data_dir" \
        --input-dir "$data_dir/cores_sum" \
        --metrics cores_sum,reference \
        --output "$data_dir/consumption_cores_sum.png" \
        "${extra_args[@]+"${extra_args[@]}"}" 2>/dev/null || true
}

_curate_graphs() {
    local tag=$1
    local src="formula/data/${SYSTEM}/${tag}"
    local dst="formula/results/${SYSTEM}/${tag}"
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
    local data_dir="formula/data/${SYSTEM}/${tag}"
    local metrics_file="formula/results/${SYSTEM}/${tag}/metrics"
    [[ -d "$data_dir/consumer" ]] || return 0
    mkdir -p "formula/results/${SYSTEM}/${tag}"
    venv/bin/python ../scripts/report_error.py --data-dir "$data_dir" --input-dir "$data_dir/consumer" --metric all \
        > "$metrics_file" 2>&1 || true
    echo "  → Metrics saved to $metrics_file"
}

# ─── Archive ──────────────────────────────────────────────────────────────────

_archive_all_existing() {
    # Check if formula/data or formula/results directories exist
    if [[ ! -d "formula/data" && ! -d "formula/results" ]]; then
        return 0
    fi
    
    local ts; ts=$(date +%Y%m%d_%H%M%S)
    local archive_base="formula/archive/${ts}"
    
    # Archive entire data directory if it exists
    if [[ -d "formula/data" ]]; then
        mkdir -p "$archive_base"
        mv "formula/data" "${archive_base}/data"
        echo "  Archived all data → formula/archive/${ts}/data/"
    fi
    
    # Archive entire results directory if it exists
    if [[ -d "formula/results" ]]; then
        mkdir -p "$archive_base"
        mv "formula/results" "${archive_base}/results"
        echo "  Archived all results → formula/archive/${ts}/results/"
    fi
}

# ─── Entry point ──────────────────────────────────────────────────────────────

_load_env

# ── plot-only mode ────────────────────────────────────────────────────────────
if [[ "${1:-}" == "plot" ]]; then
    shift
    for tag in "${TAGS[@]}"; do
        _run_tag_plots "$tag" "$@"
        _curate_graphs "$tag"
        _report_metrics "$tag"
    done
    exit 0
fi

# ── full pipeline ─────────────────────────────────────────────────────────────
N=${1:-1}
if ! [[ "$N" =~ ^[0-9]+$ ]] || (( N < 1 )); then
    echo "Usage: $0 <N>  or  $0 plot [plot-args]"
    exit 1
fi

_ensure_binaries

# Archive existing data and results before starting
echo "Archiving existing data and results..."
_archive_all_existing

ESTIMATED=$(_estimate_minutes "$N")
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Formula Evaluation — ${N} experiment(s) per tag, ${#TAGS[@]} tags"
printf "  Estimated total time: ~%d minutes (~%dh)\n" "$ESTIMATED" "$(( ESTIMATED / 60 ))"
echo "  System: ${SYSTEM}  |  Workload CPU: ${WORKLOAD_CPU}"
echo "  Timings: PRE_STRESS=${PRE_STRESS}s  OBSERVATION=${OBSERVATION}s  STRESS_DURATION=${STRESS_DURATION}s (derived)  WARMUP=${WARMUP_DURATION}s"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
sleep 3

# Backup active scaphandre binary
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
    ./test.sh "$N"

    # Save results
    local_data="formula/data/${SYSTEM}/${tag}"
    mkdir -p "$local_data"
    cp -r ./data/. "$local_data/"

    # Move scaphandre log
    [[ -f ./tmp ]] && mv ./tmp "$local_data/log"

    _run_tag_plots "$tag"
    _curate_graphs "$tag"
    _report_metrics "$tag"

    echo "  → Results saved to $local_data"
    echo "  → Curated results in formula/results/${SYSTEM}/${tag}/"
done

trap - EXIT
_restore_bin

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && \
    chown -R "${OWNER_USER}:${OWNER_GROUP}" formula/

echo ""
echo "Done. All tags evaluated."
echo "Re-plot anytime:  ./formula.sh plot [extra-args]"
