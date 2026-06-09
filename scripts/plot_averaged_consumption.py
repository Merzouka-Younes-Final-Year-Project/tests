#!/usr/bin/env python3
"""Plot averaged consumption vs time from multiple experiment JSON files.

Applies timeslide logic to convert timestamps to elapsed time, then averages
across all experiments and plots with vertical lines for disabled, stressor, and enabled events.

Usage:
  python scripts/plot_averaged_consumption.py --data-dir data --input-dir data/socket --output plots/consumption_socket.png
  python scripts/plot_averaged_consumption.py --data-dir data --input-dir data/consumer --output plots/consumption_consumer.png
"""
from __future__ import annotations

import argparse
import json
import statistics
from pathlib import Path
from typing import Optional

import matplotlib.pyplot as plt


def read_start_timestamps(start_file: Path) -> list[int]:
    """Read start timestamps, one per line for each experiment."""
    if not start_file.exists():
        return []
    with open(start_file) as f:
        return [int(line.strip()) for line in f if line.strip()]


def read_elapsed_times(elapsed_file: Path, start_file: Path) -> list[int]:
    """Read elapsed times, one per line for each experiment."""
    start_timestamps = read_start_timestamps(start_file)
    if not elapsed_file.exists():
        return []
    with open(elapsed_file) as f:
        return [int(line.strip()) - start_timestamps[i] for (i, line) in enumerate(f) if line.strip()]


def load_and_timeslide_measurements(json_file: Path, start_timestamp: int) -> list[tuple[float, float]]:
    """Load JSON measurements and convert timestamps to elapsed time."""
    try:
        with open(json_file) as f:
            data = json.load(f)
    except (json.JSONDecodeError, FileNotFoundError):
        return []
    
    rows = []
    for item in data:
        ts = item.get("timestamp")
        cons = item.get("consumption")
        if ts is None or cons is None:
            continue
        # Convert to elapsed time relative to start, scaled by dividing by 2
        elapsed = (int(ts) - start_timestamp)
        rows.append((float(elapsed), float(cons)))
    rows.sort(key=lambda x: x[0])
    return rows


def aggregate_measurements(input_dir: Path, start_file: Path) -> tuple[list[float], list[float], int]:
    """
    Load all experiment files from input_dir, apply timeslide, and aggregate.
    Uses filename numbers to index into start_timestamps array (e.g., 5.json uses start_timestamps[4]).
    Returns (averaged_times, averaged_consumption)
    """
    start_timestamps = read_start_timestamps(start_file)
    
    if not start_timestamps:
        raise SystemExit("No start timestamps found in start file")
    
    # Collect all (time, consumption) pairs across all experiments
    all_measurements = []
    
    # Process all JSON files in input directory
    json_files = sorted(input_dir.glob("*.json"))
    experiments = 0
    for json_file in json_files:
        # Extract experiment number from filename (e.g., "5.json" -> 5)
        exp_num_str = json_file.stem
        if not exp_num_str.isdigit():
            print(f"Warning: Skipping file with non-numeric name: {json_file.name}")
            continue
        
        exp_num = int(exp_num_str)
        # Convert to 0-based index
        exp_idx = exp_num - 1
        
        if exp_idx >= len(start_timestamps):
            print(f"Warning: No start timestamp for experiment {exp_num}, skipping")
            continue
        
        start_ts = start_timestamps[exp_idx]
        rows = load_and_timeslide_measurements(json_file, start_ts)
        all_measurements.extend(rows)
        experiments += 1
    
    if not all_measurements:
        return [], [], 0
    
    # Sort by time
    all_measurements.sort(key=lambda x: x[0])
    
    # Group by time and average consumption
    time_to_consumptions = {}
    for time_val, consumption in all_measurements:
        # Round to nearest second for binning
        rounded_time = round(time_val)
        if rounded_time not in time_to_consumptions:
            time_to_consumptions[rounded_time] = []
        time_to_consumptions[rounded_time].append(consumption)
    
    # Calculate averages
    averaged_times = sorted(time_to_consumptions.keys())
    averaged_consumption = [statistics.mean(time_to_consumptions[t]) for t in averaged_times]
    
    return averaged_times, averaged_consumption, experiments


def plot(times: list[float], consumption: list[float], 
         disabled_avg: Optional[float], stressor_avg: Optional[float], 
         enabled_avg: Optional[float], out: Path, experiments: int):
    """Plot averaged consumption with vertical lines for events."""
    if not times:
        raise SystemExit("No data points found to plot.")
    
    fig, ax = plt.subplots(figsize=(12, 5))
    ax.plot(times, consumption, marker=".", linewidth=1)
    
    # Add vertical lines with averages
    if disabled_avg is not None:
        ax.axvline(disabled_avg, color="red", linestyle="--", label=f"C-states disabled ({disabled_avg:.0f}s)")
    if stressor_avg is not None:
        ax.axvline(stressor_avg, color="orange", linestyle="--", label=f"Stressor started ({stressor_avg:.0f}s)")
    if enabled_avg is not None:
        ax.axvline(enabled_avg, color="green", linestyle="--", label=f"C-states enabled ({enabled_avg:.0f}s)")
    
    ax.set_xlabel("Elapsed Time (seconds)")
    ax.set_ylabel("Consumption (W)")
    ax.set_title(f"Average Power Consumption Over Time ({experiments} experiments)")
    ax.grid(alpha=0.25)
    if any([disabled_avg, stressor_avg, enabled_avg]):
        ax.legend()
    
    fig.tight_layout()
    fig.subplots_adjust(bottom=0.15)
    fig.text(0.5, 0.02, "CPU frequency: 2GHz | Averaged across all experiments", ha="center")
    
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=150)
    print(f"Saved plot to {out}")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data", help="Directory containing event timing files (start, disabled, stressor, enabled)")
    p.add_argument("--input-dir", required=True, help="Directory containing experiment JSON files to plot (e.g., data/socket or data/consumer)")
    p.add_argument("--output", default="plots/consumption.png", help="Output image path")
    args = p.parse_args()
    
    data_dir = Path(args.data_dir)
    input_dir = Path(args.input_dir)
    start_file = data_dir / "start"
    disabled_file = data_dir / "disabled"
    stressor_file = data_dir / "stressor"
    enabled_file = data_dir / "enabled"
    
    if not input_dir.exists():
        raise SystemExit(f"Input directory not found: {input_dir}")
    
    # Aggregate measurements
    times, consumption, experiments = aggregate_measurements(input_dir, start_file)
    
    # Calculate averages for event times
    disabled_times = read_elapsed_times(disabled_file, start_file)
    stressor_times = read_elapsed_times(stressor_file, start_file)
    enabled_times = read_elapsed_times(enabled_file, start_file)
    
    disabled_avg = statistics.mean(disabled_times) if disabled_times else None
    stressor_avg = statistics.mean(stressor_times) if stressor_times else None
    enabled_avg = statistics.mean(enabled_times) if enabled_times else None
    
    print(f"Disabled (avg): {disabled_avg}")
    print(f"Stressor (avg): {stressor_avg}")
    print(f"Enabled (avg): {enabled_avg}")
    
    plot(times, consumption, disabled_avg, stressor_avg, enabled_avg, Path(args.output), experiments)


if __name__ == "__main__":
    main()
