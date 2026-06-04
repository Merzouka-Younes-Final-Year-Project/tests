#!/bin/bash

echo "Disabling all C-states: $(date +%s)" | tee ./data/disabled
cpupower idle-set -D0

echo "Waiting for 60 seconds for stabilization"
sleep 60

echo "Launching main task"
taskset -c 0 /home/merzouka/code/projects/pfe/tests/stress-ng -c 1 -t 3m --cpu-method prime -q &

echo "Waiting for 60 seconds for stabilization"
sleep 60

echo "Enabling C-states: $(date +%s)" | tee ./data/enabled
cpupower idle-set --enable-all

echo "Waiting for task end..."
wait
echo "Done."
