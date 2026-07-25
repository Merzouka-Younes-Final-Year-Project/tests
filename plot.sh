#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/.env" 2>/dev/null || true

DATA_DIR=""
EXPERIMENT_TYPE="dvfs"
EXTRA_ARGS=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --type)
            if [[ "$2" == "dvfs" || "$2" == "smt" ]]; then
                EXPERIMENT_TYPE="$2"
                shift 2
            else
                echo "Error: --type must be 'dvfs' or 'smt'" >&2
                exit 1
            fi
            ;;
        *)
            if [[ -z "$DATA_DIR" && -d "$1" ]]; then
                DATA_DIR="$1"
            elif [[ -z "$DATA_DIR" ]]; then
                echo "Error: '$1' is not a valid directory" >&2
                exit 1
            else
                EXTRA_ARGS+=("$1")
            fi
            shift
            ;;
    esac
done

_py() {
    local input_dir=$1 metrics=$2 output=$3
    shift 3
    echo "  → $output ..."
    venv/bin/python scripts/plot.py \
        --data-dir "$DATA_DIR" \
        --input-dir "$input_dir" \
        --metrics "$metrics" \
        --output "$output" \
        "${EXTRA_ARGS[@]}" "$@"
    local ret=$?
    if [[ $ret -eq 0 ]]; then
        echo "    ✓ $output"
    else
        echo "    ✗ $output (exit $ret)" >&2
    fi
    return $ret
}

# ── Data-dir mode ──────────────────────────────────────────────────────

[[ -n "$DATA_DIR" ]] || { echo "Usage: $0 <data-dir> [--type dvfs|smt] [extra args...]"; exit 1; }

# Common subdirectories
echo "── Common plots ──"
[[ -d "$DATA_DIR/socket"    ]] && _py "$DATA_DIR/socket"    consumption,activation,idle,background "$DATA_DIR/consumption_socket.png"            || echo "  - socket/     — skipped (not found)"
[[ -d "$DATA_DIR/socket"    ]] && _py "$DATA_DIR/socket"    core_domain_consumption,core_domain_background "$DATA_DIR/consumption_core_domain.png" || echo "  - socket/     — skipped (not found)"
[[ -d "$DATA_DIR/cores_sum" ]] && _py "$DATA_DIR/cores_sum" cores_sum,reference "$DATA_DIR/consumption_cores_sum.png"                             || echo "  - cores_sum/  — skipped (not found)"
[[ -d "$DATA_DIR/host"      ]] && _py "$DATA_DIR/host"      consumption,activation,idle,background "$DATA_DIR/consumption_host.png"                || echo "  - host/       — skipped (not found)"
[[ -d "$DATA_DIR/consumer"  ]] && _py "$DATA_DIR/consumer"  consumption "$DATA_DIR/consumption_consumer.png"                                      || echo "  - consumer/   — skipped (not found)"
[[ -d "$DATA_DIR/overhead"  ]] && _py "$DATA_DIR/overhead"  consumption "$DATA_DIR/consumption_overhead.png"                                      || echo "  - overhead/   — skipped (not found)"
[[ -d "$DATA_DIR/expected"  ]] && _py "$DATA_DIR/expected"  expected,consumption "$DATA_DIR/consumption_expected.png"                             || echo "  - expected/   — skipped (not found)"

# Type-specific consumers
echo "── Type-specific plots ($EXPERIMENT_TYPE) ──"
if [[ "$EXPERIMENT_TYPE" == "dvfs" && -d "$DATA_DIR/consumers" ]]; then
    _py "$DATA_DIR/consumers" high_frequency_consumption,low_frequency_consumption \
        "$DATA_DIR/consumption_high_low.png"
elif [[ "$EXPERIMENT_TYPE" == "dvfs" ]]; then
    echo "  - consumers/  — skipped (not found)"
fi
if [[ "$EXPERIMENT_TYPE" == "smt" && -d "$DATA_DIR/consumers" ]]; then
    _py "$DATA_DIR/consumers" sum_adjacent,sum_separate,workload_consumption,adjacent_consumption,separate_1_consumption,separate_2_consumption \
        "$DATA_DIR/experiment_results.png"
elif [[ "$EXPERIMENT_TYPE" == "smt" ]]; then
    echo "  - consumers/  — skipped (not found)"
fi

# Per-core plots
echo "── Per-core plots ──"
if [[ -d "$DATA_DIR/cores" ]]; then
    core_count=0
    for core_dir in "$DATA_DIR/cores/"/*/; do
        [[ -d "$core_dir" ]] || continue
        core_name=$(basename "$core_dir")
        if [[ "$core_name" == "agg" ]]; then
            _py "$core_dir" avg_proportion_ratio "$core_dir/avg_proportion_ratio.png" --y-label "Ratio"
        else
            [[ "$core_name" =~ ^[0-9]+$ ]] || continue
            echo "  Core $core_name:"
            _py "$core_dir" consumption                         "$core_dir/consumption.png"
            _py "$core_dir" proportion                          "$core_dir/proportion.png"
            _py "$core_dir" coefficient                         "$core_dir/coefficient.png"
            _py "$core_dir" coefficient_diff,power_change_microwatts "$core_dir/coef_diff_vs_power_change.png"
            _py "$core_dir" proportion_ratio                    "$core_dir/proportion_ratio.png" --y-label "Ratio"
            ((core_count++))
        fi
    done
    [[ $core_count -eq 0 ]] && echo "  (no core subdirectories found)"
else
    echo "  - cores/      — skipped (not found)"
fi

# DVFS energy-diff plot
echo "── DVFS energy-diff plot ──"
if [[ "$EXPERIMENT_TYPE" == "dvfs" ]]; then
    dvfs_plot_args=()
    for arg in "${EXTRA_ARGS[@]}"; do
        case "$arg" in
            --no-legend|--no-vertical-legend) dvfs_plot_args+=("$arg") ;;
        esac
    done
    echo "  → $DATA_DIR/experiment_results.png ..."
    venv/bin/python scripts/dvfs_plot.py energy-diff \
        --data-dir "$DATA_DIR" \
        --output "$DATA_DIR/experiment_results.png" \
        "${dvfs_plot_args[@]}"
    if [[ $? -eq 0 ]]; then
        echo "    ✓ $DATA_DIR/experiment_results.png"
    else
        echo "    ✗ $DATA_DIR/experiment_results.png (exit $?)" >&2
    fi
else
    echo "  (skipped — type is smt)"
fi

echo "── All done ──"
[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" "$DATA_DIR/"
