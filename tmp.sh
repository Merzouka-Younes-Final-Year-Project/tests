#!/bin/bash
# busy_loop.sh - generates 100% CPU utilization on a given core
# Usage: ./busy_loop.sh <core_id> [duration_seconds]

CORE=${1:-1}
DURATION=${2:-0}   # 0 = run forever, until killed

busy() {
    # Pure-bash busy loop, no syscalls in the hot path -> not throttled by I/O waits
    while :; do :; done
}

if [ "$DURATION" -gt 0 ] 2>/dev/null; then
    timeout "$DURATION" taskset -c "$CORE" bash -c "$(declare -f busy); busy"
else
    exec taskset -c "$CORE" bash -c "$(declare -f busy); busy"
fi
