#!/bin/bash

run_expected=false
run_agg=false
run_validate=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --expected) run_expected=true; shift ;;
        --agg)       run_agg=true;       shift ;;
        --validate)  run_validate=true;  shift ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

function get_max_experiment_number {
    local folder=$1
    local max_num=0
    
    if [[ -d "$folder" ]]; then
        while IFS= read -r file; do
            # Extract number from filename (e.g., "1.json" -> 1)
            num=$(basename "$file" .json)
            if [[ "$num" =~ ^[0-9]+$ ]] && [[ $num -gt $max_num ]]; then
                max_num=$num
            fi
        done < <(find "$folder" -maxdepth 1 -name "*.json" -type f)
    fi
    
    echo $max_num
}

function extract_experiment_data {
    local start_ts=$1
    local end_ts=$2
    local exp_num=$3
    
    # Extract socket data for this experiment's time range
    echo "[
$(cat ./data/energy.json | grep -aE '{.+' | jq --arg start "$start_ts" --arg end "$end_ts" 'select(.sockets[0].timestamp >= ($start | tonumber) and .sockets[0].timestamp < ($end | tonumber)) | (.sockets[0].domains // [] | map(select(.name == "core")) | first) as $cd | {id: .sockets.[0].id, consumption: .sockets.[0].consumption, timestamp: .sockets.[0].timestamp, idle: (.idle // 0), activation: (.sockets[0].activation // null), background: (.sockets[0].background // 0), core_domain: $cd, core_domain_consumption: ($cd.consumption // null), core_domain_background: ($cd.background // null)}' | sed '$!s/}$/},/g' 2> /dev/null)
]" > "./data/socket/$exp_num.json"

    # Extract consumer data for this experiment's time range
    echo "[
    $(cat ./data/energy.json | grep -aE '{.+' | jq --arg start "$start_ts" --arg end "$end_ts" 'select(.consumers) | .consumers[] | select((.exe | test("stress-ng")) and .timestamp >= ($start | tonumber) and .timestamp < ($end | tonumber)) | {exe: .exe, pid: .pid, consumption: .consumption, timestamp: .timestamp, core_times_process_ns: (.core_times.process_ns // null), core_times_total_ns: (.core_times.total_ns // null), core_times_proportion: (.core_times.proportion // null)}' | sed '$!s/}$/},/g' 2> /dev/null)
]" > "./data/consumer/$exp_num.json"

    # Extract overhead data: scaphandre consumption (non-zero) summed per timestamp, paired with host total
    echo "[
$(cat ./data/energy.json | grep -aE '{.+' | jq --arg start "$start_ts" --arg end "$end_ts" 'select(.consumers) | select(.host.timestamp >= ($start | tonumber) and .host.timestamp < ($end | tonumber)) | . as $rec | ([.consumers[] | select((.exe | test("scaphandre")) and .consumption > 0)] | if length == 0 then empty else . end) | {consumption: (map(.consumption) | add), total: $rec.host.consumption, timestamp: first.timestamp, pid: first.pid}' | sed '$!s/}$/},/g' 2> /dev/null)
]" > "./data/overhead/$exp_num.json"

    # Extract host data for this experiment's time range
    echo "[
$(cat ./data/energy.json | grep -aE '{.+' | jq --arg start "$start_ts" --arg end "$end_ts" 'select(.host.timestamp >= ($start | tonumber) and .host.timestamp < ($end | tonumber)) | {consumption: .host.consumption, timestamp: .host.timestamp, idle: (.idle // 0), activation: (.host.activation // 0), background: (.host.background // 0)}' | sed '$!s/}$/},/g' 2> /dev/null)
]" > "./data/host/$exp_num.json"

    # Extract per-core data for this experiment's time range
    cat ./data/energy.json | grep -aE '{.+' | jq -c --arg start "$start_ts" --arg end "$end_ts" '
        select(.cores) |
        .cores[] |
        select(.timestamp >= ($start | tonumber) and .timestamp < ($end | tonumber)) |
        {
            id: .id,
            consumption: .consumption,
            timestamp: .timestamp,
            coefficient: (.coefficient // null),
            proportion: (.proportion // null),
            coefficient_diff: (.coefficient_diff // null),
            power_change_microwatts: (.power_change_microwatts // null),
            coefficient_diff_proportion: (.coefficient_diff_proportion // null),
            power_change_proportion: (.power_change_proportion // null),
            proportion_ratio: (
                if (.coefficient_diff_proportion // null) != null and (.power_change_proportion // null) != null and .power_change_proportion != 0
                then .coefficient_diff_proportion / .power_change_proportion
                else null
                end
            )
        }
    ' 2>/dev/null | while IFS= read -r line; do
        core_id=$(echo "$line" | jq -r '.id')
        mkdir -p "./data/cores/$core_id"
        echo "$line" >> "./data/cores/$core_id/$exp_num.ndjson"
    done
    for core_dir in ./data/cores/*/; do
        core_id=$(basename "$core_dir")
        local ndjson="$core_dir/$exp_num.ndjson"
        if [[ -f "$ndjson" ]]; then
            echo "[$(sed '$!s/}$/},/' "$ndjson")]" > "$core_dir/$exp_num.json"
            rm "$ndjson"
        fi
    done
}

# Main extraction logic
echo "Starting data extraction..."

# Create old directories if they don't exist
mkdir -p ./data/consumer/old
mkdir -p ./data/socket/old
mkdir -p ./data/host/old
mkdir -p ./data/overhead/old
mkdir -p ./data/cores_sum/old

# Archive existing files
echo "Archiving existing experiment files..."
if [[ -n "$(find ./data/consumer -maxdepth 1 -name "*.json" -type f)" ]]; then
    mv ./data/consumer/*.json ./data/consumer/old/ 2>/dev/null || true
fi

if [[ -n "$(find ./data/socket -maxdepth 1 -name "*.json" -type f)" ]]; then
    mv ./data/socket/*.json ./data/socket/old/ 2>/dev/null || true
fi

if [[ -n "$(find ./data/host -maxdepth 1 -name "*.json" -type f)" ]]; then
    mv ./data/host/*.json ./data/host/old/ 2>/dev/null || true
fi

if [[ -n "$(find ./data/overhead -maxdepth 1 -name "*.json" -type f)" ]]; then
    mv ./data/overhead/*.json ./data/overhead/old/ 2>/dev/null || true
fi

if [[ -n "$(find ./data/cores_sum -maxdepth 1 -name "*.json" -type f)" ]]; then
    mv ./data/cores_sum/*.json ./data/cores_sum/old/ 2>/dev/null || true
fi

# Archive existing core dirs
max_cores=0
if [[ -d ./data/cores ]]; then
    # Archive agg dir separately (not a numbered core dir)
    if [[ -d ./data/cores/agg ]]; then
        mkdir -p ./data/cores/agg/old
        if [[ -n "$(find ./data/cores/agg -maxdepth 1 -name "*.json" -type f)" ]]; then
            mv ./data/cores/agg/*.json ./data/cores/agg/old/ 2>/dev/null || true
        fi
    fi
    for core_dir in ./data/cores/*/; do
        [[ -d "$core_dir" ]] || continue
        [[ "$(basename "$core_dir")" =~ ^[0-9]+$ ]] || continue
        mkdir -p "$core_dir/old"
        if [[ -n "$(find "$core_dir" -maxdepth 1 -name "*.json" -type f)" ]]; then
            mv "$core_dir"*.json "$core_dir/old/" 2>/dev/null || true
        fi
        m=$(get_max_experiment_number "$core_dir/old")
        (( m > max_cores )) && max_cores=$m
    done
fi

# Get max experiment numbers from old directories
max_consumer=$(get_max_experiment_number "./data/consumer/old")
max_socket=$(get_max_experiment_number "./data/socket/old")
max_host=$(get_max_experiment_number "./data/host/old")
max_overhead=$(get_max_experiment_number "./data/overhead/old")
next_exp=$(( $(echo "$max_consumer $max_socket $max_host $max_overhead $max_cores" | awk '{m=$1; for(i=2;i<=NF;i++) if($i>m)m=$i; print m}') + 1 ))

echo "Max consumer experiment: $max_consumer"
echo "Max socket experiment: $max_socket"
echo "Max host experiment: $max_host"
echo "Max overhead experiment: $max_overhead"
echo "Max cores experiment: $max_cores"
echo "Starting new experiments from number: $next_exp"

# Read start timestamps from the timestamps csv
if [[ ! -f ./data/timestamps.csv ]]; then
    echo "Error: ./data/timestamps.csv file not found!"
    exit 1
fi

# Read all start timestamps into array (first column, skip header)
declare -a start_timestamps
while IFS= read -r ts; do
    if [[ -n "$ts" ]]; then
        start_timestamps+=("$ts")
    fi
done < <(awk -F, 'NR>1 {print $1}' ./data/timestamps.csv)

num_experiments=${#start_timestamps[@]}
echo "Found $num_experiments experiment(s) to extract"

# Extract data for each experiment
for i in "${!start_timestamps[@]}"; do
    exp_num=$(( next_exp + i ))
    current_start=${start_timestamps[$i]}
    
    # Determine end timestamp (start of next experiment or end of all data)
    if [[ $((i + 1)) -lt $num_experiments ]]; then
        next_start=${start_timestamps[$((i + 1))]}
        current_end=$next_start
    else
        # For the last experiment, use a far future timestamp
        current_end=9999999999
    fi
    
    echo "Extracting experiment $exp_num (timestamps: $current_start to $current_end)"
    extract_experiment_data "$current_start" "$current_end" "$exp_num"
done

echo "Data extraction complete. Experiments saved from $next_exp to $(( next_exp + num_experiments - 1 ))"

if $run_expected; then
    echo "Generating expected prediction data..."
    venv/bin/python scripts/expected.py --data-dir ./data
fi

if $run_agg; then
    echo "Aggregating per-core proportion ratios..."
    venv/bin/python scripts/agg_cores.py --data-dir ./data
fi

if $run_validate; then
    echo "Validating core consumption sum..."
    venv/bin/python scripts/validate_cores.py --data-dir ./data
fi
