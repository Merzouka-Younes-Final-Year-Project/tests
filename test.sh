#!/bin/bash

echo "REMINDER: Make sure you set isolcpus in the /etc/default/grub file and ran sudo grub2-mkconfig -o /boot/grub2/grub.cfg and rebooted"
DIVIDER=1

# AI: Add estimate of total test time based on the number of experiments
max_experiments_preview=${1:-1}
per_experiment=$(( (60 + 180 + 60) / DIVIDER ))
between_experiments=$(( 60 / DIVIDER ))
total=$(( max_experiments_preview * per_experiment - between_experiments ))
echo "Estimated total time: ~$(( total / 60 )) minutes (${max_experiments_preview} experiment(s))"
sleep 3

function init_structure {
    if ! [[ -d ./data/consumer ]]; then
        echo "Creating consumer folder..."
        mkdir -p ./data/consumer/
    fi

    if ! [[ -d ./data/socket ]]; then
        echo "Creating socket folder..."
        mkdir -p ./data/socket/
    fi

    echo "Cleaning up timestamp files and energy data..."
    > ./data/start
    > ./data/disabled
    > ./data/enabled
    > ./data/stressor
    > ./data/energy.json
}

function run_single_experiment {
    experiment_index=$1

    echo "=== Experiment $experiment_index ==="

    echo "Starting test..."
    start=$(date +%s)
    echo $start >> ./data/start

    echo "Disabling all C-states..."
    echo $(date +%s) >> ./data/disabled
    cpupower idle-set -D0

    echo "Waiting for $(( 60 / $DIVIDER )) seconds for stabilization"
    sleep $(( 60 / $DIVIDER ))

    echo "Launching main task..."
    echo $(date +%s) >> ./data/stressor
    taskset -c 0 /home/merzouka/code/projects/pfe/tests/stress-ng -c 1 -t "$(( 180 / $DIVIDER ))s" --cpu-method prime -q &

    echo "Waiting for $(( 60 / $DIVIDER )) seconds for stabilization"
    sleep $(( 60 / $DIVIDER ))

    echo "Enabling C-states..."
    echo $(date +%s) >> ./data/enabled
    cpupower idle-set --enable-all

    echo "Waiting for task end..."
    wait -n
    echo "Experiment $experiment_index done."
}

max_experiments=$1
if [[ "$1" == "" ]]; then
    max_experiments=1
fi

echo "Setting CPU Frequency..."
cpupower frequency-set -g performance -u 2000MHz -d 2000MHz

echo "Initializing structure..."
init_structure

echo "Creating necessary directories..."
mkdir -p ./data/consumer/old
mkdir -p ./data/socket/old

echo "Starting energy measurement tool (once for all experiments)..."
./versions/scaphandre -vvvv json --process-regex "^stress-ng.+" --file ./data/energy.json 2>tmp &
scaphandre_pid=$!
echo "Scaphandre started with PID: $scaphandre_pid"
sleep 2  # Give it time to initialize

# Run all experiments with scaphandre running
for i in $(seq 1 $max_experiments); do
    run_single_experiment $i

    if [[ $i -lt $max_experiments ]]; then
        echo "Waiting for $(( 60 / $DIVIDER )) seconds for stabilization"
        sleep $(( 60 / $DIVIDER ))
    fi
done

echo "Stopping energy measurement tool..."
kill $scaphandre_pid 2>/dev/null
wait $scaphandre_pid 2>/dev/null

echo "All experiments complete. Data ready for extraction."

echo "Extracting data..."
./extract.sh


echo "Resetting CPU Frequency..."
cpupower frequency-set -g performance -d 400MHz -u 4100MHz
