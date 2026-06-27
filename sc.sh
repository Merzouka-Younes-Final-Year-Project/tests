#!/bin/bash
# rail_coupling_test.sh
# Tests whether idle cores' Bzy_MHz tracks a loaded core's frequency
# (shared voltage rail) or stays independent (true per-core DVFS).
#
# Usage: sudo ./rail_coupling_test.sh
# Output: rail_test_results.csv

set -e

OUT="rail_test_results.csv"
LOAD_CORE=2
IDLE_CORES="0,1,3"
ALL_CORES="0,1,2,3"
SAMPLE_SECS=5
STRESS_BIN="./stress-ng"   # adjust path if needed

echo "load_pct,phase,core,avg_mhz,bzy_mhz,busy_pct" > "$OUT"

run_turbostat_capture() {
    local phase="$1"
    local load_pct="$2"
    local tmpfile=$(mktemp)

    turbostat --interval 1 --num_iterations "$SAMPLE_SECS" --cpu "$ALL_CORES" \
        --quiet --show Core,CPU,Avg_MHz,Bzy_MHz,Busy% > "$tmpfile" 2>/dev/null

    awk -v ldpct="$load_pct" -v phase="$phase" '
        NF>=5 && $2 ~ /^[0-9]+$/ {
            cpu=$2; avg[cpu]+=$3; bzy[cpu]+=$4; busy[cpu]+=$5; cnt[cpu]++
        }
        END {
            for (c in avg) {
                printf "%s,%s,%s,%.1f,%.1f,%.1f\n", ldpct, phase, c, avg[c]/cnt[c], bzy[c]/cnt[c], busy[c]/cnt[c]
            }
        }
    ' "$tmpfile" >> "$OUT"

    rm -f "$tmpfile"
}


echo "=== Phase 0: baseline, no load anywhere ==="
run_turbostat_capture "baseline" 0
sleep 2

for load in 0 25 50 75 100; do
    echo "=== Phase: core $LOAD_CORE at ${load}% load ==="
    if [ "$load" -gt 0 ]; then
        taskset -c "$LOAD_CORE" "$STRESS_BIN" -c 1 -l "$load" \
            --taskset "$LOAD_CORE" --cpu-method prime -t "$((SAMPLE_SECS + 3))s" -q &
        STRESS_PID=$!
        sleep 1   # let it ramp before sampling
    fi

    run_turbostat_capture "load_test" "$load"

    if [ "$load" -gt 0 ]; then
        wait "$STRESS_PID" 2>/dev/null || true
    fi
    sleep 2   # cool-down between phases
done

echo "Done. Results in $OUT"
echo "---"
cat "$OUT"
