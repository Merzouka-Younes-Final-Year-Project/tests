#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/.env" 2>/dev/null || true

ARCHIVE_PATH=""
ARCHIVE_VERSION=""
POSITIONAL=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --path)    ARCHIVE_PATH="$2";    shift 2 ;;
        --version) ARCHIVE_VERSION="$2"; shift 2 ;;
        *)         POSITIONAL+=("$1");   shift   ;;
    esac
done

set -- "${POSITIONAL[@]+"${POSITIONAL[@]}"}"

if [[ -n "$ARCHIVE_PATH" || -n "$ARCHIVE_VERSION" ]]; then
    [[ -n "$ARCHIVE_PATH" && -n "$ARCHIVE_VERSION" ]] || { echo "Usage: $0 --path <abs-path> --version <tag>"; exit 1; }
    DATA_DIR="${ARCHIVE_PATH%/}/${ARCHIVE_VERSION}"
    [[ -d "$DATA_DIR" ]] || { echo "ERROR: $DATA_DIR not found."; exit 1; }

    _py() { venv/bin/python ../scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$1" --metrics "$2" --output "$3" "${@:4}"; }

    [[ -d "$DATA_DIR/socket"   ]] && _py "$DATA_DIR/socket"   consumption,activation,idle,background "$DATA_DIR/consumption_socket.png" "${@}"
    [[ -d "$DATA_DIR/socket"   ]] && _py "$DATA_DIR/socket"   core_domain_consumption,core_domain_background "$DATA_DIR/consumption_core_domain.png" "${@}" 2>/dev/null || true
    [[ -d "$DATA_DIR/cores_sum" ]] && _py "$DATA_DIR/cores_sum" cores_sum,reference "$DATA_DIR/consumption_cores_sum.png" "${@}" 2>/dev/null || true
    [[ -d "$DATA_DIR/host"     ]] && _py "$DATA_DIR/host"     consumption,activation,idle,background "$DATA_DIR/consumption_host.png" "${@}"
    [[ -d "$DATA_DIR/consumer" ]] && _py "$DATA_DIR/consumer" consumption                            "$DATA_DIR/consumption_consumer.png" "${@}"
    [[ -d "$DATA_DIR/overhead" ]] && _py "$DATA_DIR/overhead" consumption                            "$DATA_DIR/consumption_overhead.png" "${@}"
    [[ -d "$DATA_DIR/expected" ]] && _py "$DATA_DIR/expected" expected,consumption                   "$DATA_DIR/consumption_expected.png" "${@}"

    for core_dir in "$DATA_DIR/cores/"/*/; do
        [[ -d "$core_dir" ]] || continue
        core_name=$(basename "$core_dir")
        if [[ "$core_name" == "agg" ]]; then
            [[ -d "$core_dir" ]] && _py "$core_dir" avg_proportion_ratio "$core_dir/avg_proportion_ratio.png" --y-label "Ratio" "${@}"
        else
            _py "$core_dir" consumption                            "$core_dir/consumption.png" "${@}"
            _py "$core_dir" proportion                             "$core_dir/proportion.png" "${@}"
            _py "$core_dir" coefficient                            "$core_dir/coefficient.png" "${@}"
            _py "$core_dir" coefficient_diff,power_change_microwatts "$core_dir/coef_diff_vs_power_change.png" "${@}"
            _py "$core_dir" proportion_ratio                       "$core_dir/proportion_ratio.png" --y-label "Ratio" "${@}"
        fi
    done

    [[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" "$DATA_DIR/"
    exit 0
fi

case "$1" in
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
    *)
        echo "Usage: $0 [current|historic]"
        echo "       $0 --path <abs-path> --version <tag>"
        exit 1
        ;;
esac

mkdir -p plots
venv/bin/python ../scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$SOCKET_DIR" --metrics consumption,activation,idle,background --output "plots/consumption_socket${SUFFIX}.png"
venv/bin/python ../scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$SOCKET_DIR" --metrics core_domain_consumption,core_domain_background --output "plots/consumption_core_domain${SUFFIX}.png" 2>/dev/null || true
venv/bin/python ../scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$DATA_DIR/cores_sum" --metrics cores_sum,reference --output "plots/consumption_cores_sum${SUFFIX}.png" 2>/dev/null || true
venv/bin/python ../scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$CONSUMER_DIR" --metrics consumption --output "plots/consumption_consumer${SUFFIX}.png"
venv/bin/python ../scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$DATA_DIR/expected" --metrics expected,consumption --output "plots/consumption_expected${SUFFIX}.png"

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" plots/
