#!/bin/bash
# test_pid_retrieval.sh — Validate CPU-based PID matching for _record_stressor_pid
#
# Starts two stress-ng processes on different CPUs, runs the matching logic,
# and outputs PIDs + pgrep -a for manual validation.

source "$(dirname "$0")/common.sh"

env_file="$(dirname "$0")/.env"
[[ -f "$env_file" ]] && source "$env_file"
CPU1="${WORKLOAD_CPU:-2}"
CPU2="${IDLE_CPUS%%,*}"
CPU2="${CPU2:-1}"

trap 'echo ""; echo "Cleaning up..."; pkill -f "stress-ng.*--taskset" 2>/dev/null; wait 2>/dev/null' EXIT

echo "=== PID Retrieval Test ==="
echo "CPU1: $CPU1   CPU2: $CPU2"
echo ""

echo "Starting stressor 1 on CPU $CPU1 (30s)..."
taskset -c "$CPU1" ./stress-ng -c 1 -t 30s --taskset "$CPU1" --cpu-method prime -q &
echo "Starting stressor 2 on CPU $CPU2 (30s)..."
taskset -c "$CPU2" ./stress-ng -c 1 -t 30s --taskset "$CPU2" --cpu-method prime -q &

sleep 1

# Inline the NEW _record_stressor_pid logic that echoes PID
_new_record_stressor_pid() {
    local tag=$1
    local cpu=${2:-}
    sleep $PID_RETRIEVAL
    local pid
    if [[ -n "$cpu" ]]; then
        for _candidate in $(pgrep -a stress-ng | grep stress-ng-cpu | awk '{print $1}'); do
            local _ppid
            _ppid=$(awk '{print $4}' "/proc/$_candidate/stat" 2>/dev/null) || continue
            if tr '\0' ' ' < "/proc/$_ppid/cmdline" 2>/dev/null | grep -q "taskset ${cpu}"; then
                pid=$_candidate
                break
            fi
        done
    fi
    if [[ -z "$pid" ]]; then
        pid=$(pgrep -a stress-ng | grep stress-ng-cpu | awk '{print $1}' | head -1)
    fi
    echo "$pid"
}

echo "=== PID Capture (new CPU-based matching) ==="
echo "CPU $CPU1 → $(_new_record_stressor_pid "x" "$CPU1")"
echo "CPU $CPU2 → $(_new_record_stressor_pid "x" "$CPU2")"

echo ""
echo "=== pgrep -a stress-ng (for manual validation) ==="
pgrep -a stress-ng

echo ""
echo "Done. Run 'pkill -f stress-ng' if cleanup didn't catch everything."
