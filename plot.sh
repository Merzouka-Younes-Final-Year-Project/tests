#!/bin/bash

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
venv/bin/python scripts/plot_averaged_consumption.py --data-dir "$DATA_DIR" --input-dir "$SOCKET_DIR" --output "plots/consumption_socket${SUFFIX}.png"
venv/bin/python scripts/plot_averaged_consumption.py --data-dir "$DATA_DIR" --input-dir "$CONSUMER_DIR" --output "plots/consumption_consumer${SUFFIX}.png"
