#!/bin/bash

function get_max_experiment_number {
    local folder=$1
    local max_num=0

    if [[ -d "$folder" ]]; then
        while IFS= read -r file; do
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
    local version=$4

    local host_dir="./data/$version/host"
    local consumer_dir="./data/$version/consumer"
    mkdir -p "$host_dir" "$consumer_dir"

    # Extract host (socket) data
    echo "[
$(cat ./data/energy.json | grep -aE '{.+' | jq --arg start "$start_ts" --arg end "$end_ts" 'select(.sockets[0].timestamp >= ($start | tonumber) and .sockets[0].timestamp < ($end | tonumber)) | {id: .sockets.[0].id, consumption: .sockets.[0].consumption, timestamp: .sockets.[0].timestamp, idle: (.idle // 0)}' | sed '$!s/}$/},/g' 2>/dev/null)
]" > "$host_dir/$exp_num.json"

    # Extract consumer data
    echo "[
$(cat ./data/energy.json | grep -aE '{.+' | jq --arg start "$start_ts" --arg end "$end_ts" '.consumers.[] | select(.exe | contains("stress-ng")) | select(.timestamp >= ($start | tonumber) and .timestamp < ($end | tonumber))' | sed '$!s/}$/},/g' 2>/dev/null)
]" > "$consumer_dir/$exp_num.json"
}

function append_metadata_files {
    local ts=$1
    local version=$2

    local version_dir="./data/$version"
    mkdir -p "$version_dir"

    for metafile in disabled enabled start stressor; do
        local src="./data/$metafile"
        if [[ ! -f "$src" ]]; then
            continue
        fi
        # Find the line matching this timestamp (first column) and version (second column)
        # Then append only the timestamp (first column) to the version's metafile
        grep -E "^${ts}[[:space:]]+${version}([[:space:]]|$)" "$src" \
            | awk '{print $1}' \
            >> "$version_dir/$metafile"
    done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
echo "Starting data extraction..."

if [[ ! -f ./data/start ]]; then
    echo "Error: ./data/start file not found!"
    exit 1
fi

# Parse the start file: each line is "<timestamp> <version>"
declare -a all_timestamps
declare -a all_versions

while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    ts=$(echo "$line" | awk '{print $1}')
    ver=$(echo "$line" | awk '{print $2}')
    all_timestamps+=("$ts")
    all_versions+=("$ver")
done < ./data/start

num_total=${#all_timestamps[@]}
echo "Found $num_total total experiment record(s)"

# Collect unique versions
declare -A seen_versions
for ver in "${all_versions[@]}"; do
    seen_versions["$ver"]=1
done
echo "Versions detected: ${!seen_versions[*]}"

# For each version, track the next experiment number to assign
declare -A version_next_exp

for ver in "${!seen_versions[@]}"; do
    host_dir="./data/$ver/host"
    consumer_dir="./data/$ver/consumer"
    mkdir -p "$host_dir" "$consumer_dir"

    max_host=$(get_max_experiment_number "$host_dir")
    max_consumer=$(get_max_experiment_number "$consumer_dir")
    max=$(echo "$max_host $max_consumer" | awk '{print ($1 > $2 ? $1 : $2)}')
    version_next_exp["$ver"]=$(( max + 1 ))
    echo "Version $ver: existing max experiment = $max, next = ${version_next_exp[$ver]}"
done

# Extract experiments in order
for i in "${!all_timestamps[@]}"; do
    current_start=${all_timestamps[$i]}
    current_ver=${all_versions[$i]}

    # End timestamp: next record's start (regardless of version), or far future for last
    if [[ $((i + 1)) -lt $num_total ]]; then
        current_end=${all_timestamps[$((i + 1))]}
    else
        current_end=9999999999
    fi

    exp_num=${version_next_exp[$current_ver]}
    version_next_exp[$current_ver]=$(( exp_num + 1 ))

    echo "Extracting experiment $exp_num for version $current_ver (timestamps: $current_start to $current_end)"
    extract_experiment_data "$current_start" "$current_end" "$exp_num" "$current_ver"
done

# Process metadata files (disabled, enabled, start, stressor)
echo "Distributing metadata files by version..."

for i in "${!all_timestamps[@]}"; do
    ts=${all_timestamps[$i]}
    ver=${all_versions[$i]}
    append_metadata_files "$ts" "$ver"
done

echo "Data extraction complete."
echo "Output structure:"
for ver in "${!seen_versions[@]}"; do
    echo "  ./data/$ver/{host,consumer,disabled,enabled,start,stressor}"
done
