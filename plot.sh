#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/.env" 2>/dev/null || true

MODE=""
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
        current|historic)
            MODE="$1"
            shift
            ;;
        *)
            if [[ -z "$MODE" && -z "$DATA_DIR" && -d "$1" ]]; then
                DATA_DIR="$1"
            elif [[ -z "$MODE" && -z "$DATA_DIR" ]]; then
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
    venv/bin/python scripts/plot.py \
        --data-dir "$DATA_DIR" \
        --input-dir "$input_dir" \
        --metrics "$metrics" \
        --output "$output" \
        "${EXTRA_ARGS[@]}" "$@"
}

# ── Legacy current/historic mode ────────────────────────────────────────

if [[ -n "$MODE" ]]; then
    case "$MODE" in
        current)
            DATA_DIR="data"
            SOCKET_DIR="data/socket"
            CONSUMER_DIR="data/consumer"
            SUFFIX="_new"
            ;;
        historic)
            DATA_DIR="historic"
            SOCKET_DIR="historic/socket"
            CONSUMER_DIR="historic/consumer"
            SUFFIX="_historic"
            ;;
    esac

    mkdir -p plots
    venv/bin/python scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$SOCKET_DIR" --metrics consumption,activation,idle,background --output "plots/consumption_socket${SUFFIX}.png" "${EXTRA_ARGS[@]}"
    venv/bin/python scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$SOCKET_DIR" --metrics core_domain_consumption,core_domain_background --output "plots/consumption_core_domain${SUFFIX}.png" "${EXTRA_ARGS[@]}" 2>/dev/null || true
    venv/bin/python scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$DATA_DIR/cores_sum" --metrics cores_sum,reference --output "plots/consumption_cores_sum${SUFFIX}.png" "${EXTRA_ARGS[@]}" 2>/dev/null || true
    venv/bin/python scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$CONSUMER_DIR" --metrics consumption --output "plots/consumption_consumer${SUFFIX}.png" "${EXTRA_ARGS[@]}"
    venv/bin/python scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$DATA_DIR/expected" --metrics expected,consumption --output "plots/consumption_expected${SUFFIX}.png" "${EXTRA_ARGS[@]}"

    [[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" plots/
    exit 0
fi

# ── Data-dir mode ──────────────────────────────────────────────────────

[[ -n "$DATA_DIR" ]] || { echo "Usage: $0 <data-dir> [--type dvfs|smt] [extra args...]"; exit 1; }

# Common subdirectories
[[ -d "$DATA_DIR/socket"    ]] && _py "$DATA_DIR/socket"    consumption,activation,idle,background "$DATA_DIR/consumption_socket.png"
[[ -d "$DATA_DIR/socket"    ]] && _py "$DATA_DIR/socket"    core_domain_consumption,core_domain_background "$DATA_DIR/consumption_core_domain.png" 2>/dev/null || true
[[ -d "$DATA_DIR/cores_sum" ]] && _py "$DATA_DIR/cores_sum" cores_sum,reference "$DATA_DIR/consumption_cores_sum.png" 2>/dev/null || true
[[ -d "$DATA_DIR/host"      ]] && _py "$DATA_DIR/host"      consumption,activation,idle,background "$DATA_DIR/consumption_host.png"
[[ -d "$DATA_DIR/consumer"  ]] && _py "$DATA_DIR/consumer"  consumption "$DATA_DIR/consumption_consumer.png"
[[ -d "$DATA_DIR/overhead"  ]] && _py "$DATA_DIR/overhead"  consumption "$DATA_DIR/consumption_overhead.png"
[[ -d "$DATA_DIR/expected"  ]] && _py "$DATA_DIR/expected"  expected,consumption "$DATA_DIR/consumption_expected.png"

# Type-specific consumers
if [[ "$EXPERIMENT_TYPE" == "dvfs" && -d "$DATA_DIR/consumers" ]]; then
    _py "$DATA_DIR/consumers" high_frequency_consumption,low_frequency_consumption \
        "$DATA_DIR/consumption_high_low.png"
fi
if [[ "$EXPERIMENT_TYPE" == "smt" && -d "$DATA_DIR/consumers" ]]; then
    _py "$DATA_DIR/consumers" sum_workload_adjacent,sum_workload_separate,workload_consumption,adjacent_consumption,separate_consumption \
        "$DATA_DIR/experiment_results.png"
fi

# Per-core plots
for core_dir in "$DATA_DIR/cores/"/*/; do
    [[ -d "$core_dir" ]] || continue
    core_name=$(basename "$core_dir")
    if [[ "$core_name" == "agg" ]]; then
        _py "$core_dir" avg_proportion_ratio "$core_dir/avg_proportion_ratio.png" --y-label "Ratio"
    else
        [[ "$core_name" =~ ^[0-9]+$ ]] || continue
        _py "$core_dir" consumption                         "$core_dir/consumption.png"
        _py "$core_dir" proportion                          "$core_dir/proportion.png"
        _py "$core_dir" coefficient                         "$core_dir/coefficient.png"
        _py "$core_dir" coefficient_diff,power_change_microwatts "$core_dir/coef_diff_vs_power_change.png"
        _py "$core_dir" proportion_ratio                    "$core_dir/proportion_ratio.png" --y-label "Ratio"
    fi
done

# DVFS energy-diff plot
if [[ "$EXPERIMENT_TYPE" == "dvfs" ]]; then
    dvfs_plot_args=()
    for arg in "${EXTRA_ARGS[@]}"; do
        case "$arg" in
            --no-legend|--no-vertical-legend) dvfs_plot_args+=("$arg") ;;
        esac
    done
    venv/bin/python scripts/dvfs_plot.py energy-diff \
        --data-dir "$DATA_DIR" \
        --output "$DATA_DIR/experiment_results.png" \
        "${dvfs_plot_args[@]}" 2>/dev/null || true
fi

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" "$DATA_DIR/"
