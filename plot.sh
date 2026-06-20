#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/.env" 2>/dev/null || true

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
        exit 1
        ;;
esac

mkdir -p plots
venv/bin/python scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$SOCKET_DIR" --metrics consumption,activation,idle,background --output "plots/consumption_socket${SUFFIX}.png"
venv/bin/python scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$CONSUMER_DIR" --metrics consumption --output "plots/consumption_consumer${SUFFIX}.png"
venv/bin/python scripts/plot.py --data-dir "$DATA_DIR" --input-dir "$DATA_DIR/expected" --metrics expected,consumption --output "plots/consumption_expected${SUFFIX}.png"

[[ -n "${OWNER_USER:-}" && -n "${OWNER_GROUP:-}" ]] && chown -R "${OWNER_USER}:${OWNER_GROUP}" plots/
