#!/bin/bash

function create_or_update_experiment_counter {
    experiment=1 
    if [[ -e ./data/experiment ]]; then
        experiment=$(( $(cat ./data/experiment) + 1 ))
    fi
    echo $experiment > ./data/experiment

    echo $experiment
}

function init_structure {
    if ! [[ -d ./data/consumer ]]; then
        echo "Creating consumer folder..."
        mkdir -p ./data/consumer/
    fi

    if ! [[ -d ./data/socket ]]; then
        echo "Creating socket folder..."
        mkdir -p ./data/socket/
    fi

    if [[ "$1" == "1" ]]; then
        > ./data/start
        > ./data/disabled
        > ./data/enabled
        > ./data/stressor
        rm -f ./data/consumer/*
        rm -f ./data/socket/*
    fi
}

function extract_data {
    expriment=$1

    echo "[
$(cat ./data/energy.json | grep -E '{.+' | jq '{id: .sockets.[0].id, consumption: .sockets.[0].consumption, timestamp: .sockets.[0].timestamp}' | sed '$!s/}$/},/g' 2> /dev/null)
]" > "./data/socket/$experiment.json"

    echo "[
$(cat ./data/energy.json | grep -E '{.+' | jq '.consumers.[] | select(.exe | contains("stress-ng"))' | sed '$!s/}$/},/g')
]" > "./data/consumer/$experiment.json"
}

function test {
    experiment=$(create_or_update_experiment_counter)
    echo "Experiment number: $experiment"
    init_structure $1

    echo "Starting energy measurement tool..."
    ../schaphandre/target/release/scaphandre json --process-regex "^stress-ng.+" --file ./data/energy.json 2>/dev/null &
    scaphandre_pid=$!
    echo "Scaphandre started with PID: $scaphandre_pid"
    sleep 2  # Give it time to initialize

    echo "Starting test..."
    start=$(date +%s)
    echo $start >> ./data/start

    echo "Disabling all C-states..."
    echo $(( $(date +%s) - $start  )) >> ./data/disabled
    cpupower idle-set -D0

    echo "Waiting for 60 seconds for stabilization"
    sleep 60

    echo "Launching main task..."
    echo $(( $(date +%s) - $start )) >> ./data/stressor
    taskset -c 0 /home/merzouka/code/projects/pfe/tests/stress-ng -c 1 -t 3m --cpu-method prime -q &

    echo "Waiting for 60 seconds for stabilization"
    sleep 60

    echo "Enabling C-states..."
    echo $(( $(date +%s) - $start )) >> ./data/enabled
    cpupower idle-set --enable-all

    echo "Waiting for task end..."
    wait -n
    echo "Done."

    echo "Stopping energy measurement tool..."
    kill $scaphandre_pid 2>/dev/null
    wait $scaphandre_pid 2>/dev/null

    extract_data $1

    # Reset measurements file for next experiment
    > ./data/energy.json
}


max_expiremnts=$1
if [[ "$1" == "" ]]; then
    max_expiremnts=1
fi

for i in $(seq 1 $max_expiremnts); do
    test

    echo "Waiting for 60 seconds for stabalization"
    sleep 60
done
