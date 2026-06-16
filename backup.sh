#!/bin/bash

# Prompt for version label
read -rp "Which version is this data for? (e.g. v1, v2, custom label): " version_label
read -rp "Confirm: backing up data for version '$version_label'. Proceed? [y/N]: " confirm
[[ "$confirm" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }

HISTORIC="./historic"
mkdir -p "$HISTORIC/socket" "$HISTORIC/consumer"

# Find next available index (max across both dirs)
max=0
for f in "$HISTORIC/socket/"*.json "$HISTORIC/consumer/"*.json; do
    [[ -f "$f" ]] || continue
    n=$(basename "$f" .json)
    [[ "$n" =~ ^[0-9]+$ ]] && (( n > max )) && max=$n
done

# Append timestamp rows (skip header if historic file already exists)
src="./data/timestamps.csv"
if [[ -f "$src" ]]; then
    if [[ ! -f "$HISTORIC/timestamps.csv" ]]; then
        cp "$src" "$HISTORIC/timestamps.csv"
    else
        tail -n +2 "$src" >> "$HISTORIC/timestamps.csv"
    fi
fi

# Copy socket and consumer JSONs with renumbered filenames (old/ first, then upper)
for dir in socket consumer; do
    idx=$((max + 1))
    for f in ./data/$dir/old/*.json ./data/$dir/*.json; do
        [[ -f "$f" ]] || continue
        cp "$f" "$HISTORIC/$dir/$idx.json"
        (( idx++ ))
    done
done

echo "Backup complete for version '$version_label'. Files start at index $((max + 1))."
