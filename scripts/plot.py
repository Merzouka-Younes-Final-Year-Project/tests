#!/usr/bin/env python3
"""Plot aggregated consumption vs time from multiple experiment JSON files.

Applies timeslide logic to convert timestamps to elapsed time, filters out outliers,
aggregates across all experiments using various techniques (mean, median, min, max),
and plots with percentile bands and vertical event lines.

Usage:
  python scripts/plot_aggregated_consumption.py --data-dir data --input-dir data/socket --output plots/consumption_socket.png
  python scripts/plot_aggregated_consumption.py --input-dir data/consumer --agg median --remove-outliers --experiments 1-10
"""
from __future__ import annotations

import argparse
import csv
import json
from pathlib import Path
from typing import Optional

import matplotlib.pyplot as plt
import numpy as np


def parse_experiment_range(range_str: str) -> set[int]:
    """Parse a range string like '1-3' or '1,2,5' into a set of integers."""
    if not range_str:
        return set()
    result = set()
    for part in range_str.split(','):
        if '-' in part:
            start, end = map(int, part.split('-'))
            result.update(range(start, end + 1))
        else:
            result.add(int(part))
    return result


def read_timestamps_csv(csv_file: Path, start_col: str = "start") -> tuple[list[int], dict[str, list[int]]]:
    """Read timestamps.csv and return (start_values, {col: [elapsed_times_per_experiment]}).

    All non-start columns are returned as elapsed times relative to the start column.
    """
    if not csv_file.exists():
        return [], {}
    with open(csv_file) as f:
        reader = csv.DictReader(f)
        rows = list(reader)
        cols = reader.fieldnames or []
    if not rows or start_col not in cols:
        return [], {}
    start_values = [int(row[start_col]) for row in rows]
    elapsed: dict[str, list[int]] = {
        col: [int(row[col]) - start_values[i] for i, row in enumerate(rows)]
        for col in cols if col != start_col
    }
    return start_values, elapsed


def load_and_timeslide_measurements(json_file: Path, start_timestamp: int, total: bool = False) -> list[tuple[float, float, float, Optional[float], Optional[float], Optional[float]]]:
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
        elapsed = (int(ts) - start_timestamp)
        idle = item.get("idle", 0) or 0
        host_total = item["total"] if "total" in item else None
        activation = item.get("activation")
        background = item.get("background")
        if total:
            rows.append((float(elapsed), float(cons) + float(idle), 0.0, None, None, None))
        else:
            rows.append((float(elapsed), float(cons), float(idle), 
                        float(host_total) if host_total is not None else None,
                        float(activation) if activation is not None else None,
                        float(background) if background is not None else None))
    rows.sort(key=lambda x: x[0])
    return rows


def load_all_experiments(input_dir: Path, start_values: list[int], total: bool, exp_range: set[int] = None) -> list[tuple[int, list[tuple[float, float, float]]]]:
    """Load experiment files sequentially, handling arbitrary numeric names and filtering."""
    if not start_values:
        raise SystemExit("No start timestamps found in timestamps file")

    # Fetch and strictly sort numerically
    json_files = [f for f in input_dir.glob("*.json") if f.stem.isdigit()]
    json_files.sort(key=lambda f: int(f.stem))

    if exp_range:
        json_files = [f for f in json_files if int(f.stem) in exp_range]

    results = []
    for exp_idx, json_file in enumerate(json_files):
        exp_num = int(json_file.stem)

        if exp_idx >= len(start_values):
            print(f"Warning: No start timestamp for chronological execution index {exp_idx} (File {json_file.name}), skipping")
            continue

        start_ts = start_values[exp_idx]
        rows = load_and_timeslide_measurements(json_file, start_ts, total=total)
        if rows:
            results.append((exp_num, rows))

    return results


def remove_outlier_experiments(experiments_data: list[tuple[int, list]]) -> list[tuple[int, list]]:
    """Remove useless experiments using the IQR method based on their mean consumption."""
    if not experiments_data:
        return []

    # Calculate an overall scalar (mean consumption) to represent each experiment
    exp_means = [np.mean([r[1] for r in rows]) for _, rows in experiments_data]

    Q1, Q3 = np.percentile(exp_means, [25, 75])
    IQR = Q3 - Q1
    lower_bound = Q1 - 1.5 * IQR
    upper_bound = Q3 + 1.5 * IQR

    filtered_data = []
    for (exp_num, rows), mean_val in zip(experiments_data, exp_means):
        if lower_bound <= mean_val <= upper_bound:
            filtered_data.append((exp_num, rows))
        else:
            print(f"Removed outlier Experiment {exp_num} (Mean: {mean_val:.2f}W | Valid: [{lower_bound:.2f}W, {upper_bound:.2f}W])")

    return filtered_data


def aggregate_measurements(experiments_data: list[tuple[int, list]], agg_method: str) -> dict:
    """Group measurements by time and calculate chosen aggregation and percentiles."""
    all_measurements = []
    for _, rows in experiments_data:
        all_measurements.extend(rows)
    
    if not all_measurements:
        return {}
    
    # Sort and group by time
    all_measurements.sort(key=lambda x: x[0])
    time_to_consumptions = {}
    time_to_idles = {}
    time_to_totals = {}
    time_to_activations = {}
    time_to_backgrounds = {}
    has_total = any(len(r) > 3 and r[3] is not None for r in all_measurements)
    has_activation = any(len(r) > 4 and r[4] is not None for r in all_measurements)
    has_background = any(len(r) > 5 and r[5] is not None for r in all_measurements)
    
    for measurement in all_measurements:
        time_val = measurement[0]
        consumption = measurement[1]
        idle = measurement[2]
        host_total = measurement[3] if len(measurement) > 3 else None
        activation = measurement[4] if len(measurement) > 4 else None
        background = measurement[5] if len(measurement) > 5 else None
        
        rounded_time = round(time_val)
        time_to_consumptions.setdefault(rounded_time, []).append(consumption)
        time_to_idles.setdefault(rounded_time, []).append(idle)
        if has_total and host_total is not None:
            time_to_totals.setdefault(rounded_time, []).append(host_total)
        if has_activation and activation is not None:
            time_to_activations.setdefault(rounded_time, []).append(activation)
        if has_background and background is not None:
            time_to_backgrounds.setdefault(rounded_time, []).append(background)
    
    averaged_times = sorted(time_to_consumptions.keys())
    
    # Map aggregation method
    agg_funcs = {
        'mean': np.mean,
        'average': np.mean,
        'median': np.median,
        'min': np.min,
        'max': np.max
    }
    func = agg_funcs.get(agg_method, np.mean)

    # Calculate metrics
    results = {'times': averaged_times, 'has_total': has_total, 'has_activation': has_activation, 'has_background': has_background}
    
    for key, data_dict in [('cons', time_to_consumptions), ('idle', time_to_idles)]:
        results[f'{key}_agg'] = [func(data_dict[t]) for t in averaged_times]
        results[f'{key}_p5'] = [np.percentile(data_dict[t], 5) for t in averaged_times]
        results[f'{key}_p25'] = [np.percentile(data_dict[t], 25) for t in averaged_times]
        results[f'{key}_p75'] = [np.percentile(data_dict[t], 75) for t in averaged_times]
        results[f'{key}_p95'] = [np.percentile(data_dict[t], 95) for t in averaged_times]

    if has_total:
        total_times = [t for t in averaged_times if t in time_to_totals]
        results['total_times'] = total_times
        for suffix, fn in [('agg', func), ('p5', lambda v: np.percentile(v, 5)), ('p25', lambda v: np.percentile(v, 25)),
                           ('p75', lambda v: np.percentile(v, 75)), ('p95', lambda v: np.percentile(v, 95))]:
            results[f'total_{suffix}'] = [fn(time_to_totals[t]) for t in total_times]

    if has_activation:
        activation_times = [t for t in averaged_times if t in time_to_activations]
        results['activation_times'] = activation_times
        for suffix, fn in [('agg', func), ('p5', lambda v: np.percentile(v, 5)), ('p25', lambda v: np.percentile(v, 25)),
                           ('p75', lambda v: np.percentile(v, 75)), ('p95', lambda v: np.percentile(v, 95))]:
            results[f'activation_{suffix}'] = [fn(time_to_activations[t]) for t in activation_times]

    if has_background:
        background_times = [t for t in averaged_times if t in time_to_backgrounds]
        results['background_times'] = background_times
        for suffix, fn in [('agg', func), ('p5', lambda v: np.percentile(v, 5)), ('p25', lambda v: np.percentile(v, 25)),
                           ('p75', lambda v: np.percentile(v, 75)), ('p95', lambda v: np.percentile(v, 95))]:
            results[f'background_{suffix}'] = [fn(time_to_backgrounds[t]) for t in background_times]

    return results


def plot_aggregated(agg_data: dict, event_times: dict[str, list[int]], out: Path,
                    experiments_count: int, legend: bool, min_legend: bool, total: bool, no_idle: bool, agg_method: str):
    """Plot aggregated consumption with IQR and 5th/95th percentile bands."""
    if not agg_data:
        raise SystemExit("No data points found to plot.")
    
    fig, ax = plt.subplots(figsize=(12, 5))
    times_arr = np.array(agg_data['times'])
    
    # Plot Consumption/Total
    cons_label = "Total" if total else "Consumption"
    cons_color = "tab:blue"
    ax.plot(times_arr, agg_data['cons_agg'], color=cons_color, linewidth=1.5,
            label=None if min_legend else f"{cons_label} ({agg_method})")
    ax.fill_between(times_arr, agg_data['cons_p25'], agg_data['cons_p75'], color=cons_color, alpha=0.3,
                    label=None if min_legend else "IQR (25th-75th)")
    ax.fill_between(times_arr, agg_data['cons_p5'], agg_data['cons_p95'], color=cons_color, alpha=0.1,
                    label=None if min_legend else "5th & 95th Percentiles")
    
    # Plot Idle
    if not total and not no_idle:
        idle_color = "tab:gray"
        ax.plot(times_arr, agg_data['idle_agg'], color=idle_color, linewidth=1.5,
                label=None if min_legend else f"Idle ({agg_method})")
        ax.fill_between(times_arr, agg_data['idle_p25'], agg_data['idle_p75'], color=idle_color, alpha=0.3)
        ax.fill_between(times_arr, agg_data['idle_p5'], agg_data['idle_p95'], color=idle_color, alpha=0.1)

    # Plot host total if present
    if not total and agg_data.get('has_total'):
        total_times_arr = np.array(agg_data['total_times'])
        total_color = "tab:orange"
        ax.plot(total_times_arr, agg_data['total_agg'], color=total_color, linewidth=1.5,
                label=None if min_legend else f"Host Total ({agg_method})")
        ax.fill_between(total_times_arr, agg_data['total_p25'], agg_data['total_p75'], color=total_color, alpha=0.3)
        ax.fill_between(total_times_arr, agg_data['total_p5'], agg_data['total_p95'], color=total_color, alpha=0.1)

    # Plot activation if present
    if agg_data.get('has_activation'):
        activation_times_arr = np.array(agg_data['activation_times'])
        activation_color = "tab:green"
        ax.plot(activation_times_arr, agg_data['activation_agg'], color=activation_color, linewidth=1.5,
                label=None if min_legend else f"Activation ({agg_method})")
        ax.fill_between(activation_times_arr, agg_data['activation_p25'], agg_data['activation_p75'], color=activation_color, alpha=0.3)
        ax.fill_between(activation_times_arr, agg_data['activation_p5'], agg_data['activation_p95'], color=activation_color, alpha=0.1)

    # Plot background if present
    if agg_data.get('has_background'):
        background_times_arr = np.array(agg_data['background_times'])
        background_color = "tab:purple"
        ax.plot(background_times_arr, agg_data['background_agg'], color=background_color, linewidth=1.5,
                label=None if min_legend else f"Background ({agg_method})")
        ax.fill_between(background_times_arr, agg_data['background_p25'], agg_data['background_p75'], color=background_color, alpha=0.3)
        ax.fill_between(background_times_arr, agg_data['background_p5'], agg_data['background_p95'], color=background_color, alpha=0.1)

    if min_legend:
        # Generic series entries
        from matplotlib.lines import Line2D
        handles = [Line2D([0], [0], color="tab:blue", linewidth=1.5, label=cons_label)]
        if not total and not no_idle:
            handles.append(Line2D([0], [0], color="tab:gray", linewidth=1.5, label="Idle"))
        if not total and agg_data.get('has_total'):
            handles.append(Line2D([0], [0], color="tab:orange", linewidth=1.5, label="Host Total"))
        if agg_data.get('has_activation'):
            handles.append(Line2D([0], [0], color="tab:green", linewidth=1.5, label="Activation"))
        if agg_data.get('has_background'):
            handles.append(Line2D([0], [0], color="tab:purple", linewidth=1.5, label="Background"))
    
    # Add vertical event lines
    event_colors = plt.cm.tab10.colors
    for i, (col, times) in enumerate(event_times.items()):
        if times:
            avg = np.mean(times)
            ax.axvline(avg, linestyle="--", color=event_colors[i % len(event_colors)], label=f"{col} ({avg:.0f}s)")
    
    ax.set_xlabel("Elapsed Time (seconds)")
    ax.set_ylabel("Consumption (W)")
    ax.set_title(f"{agg_method.capitalize()} Power Consumption Over Time ({experiments_count} Valid Experiments)")
    ax.grid(alpha=0.25)
    
    if legend:
        ax.legend()
    elif min_legend:
        event_handles, _ = ax.get_legend_handles_labels()
        ax.legend(handles=handles + event_handles, fontsize="small")
    
    fig.tight_layout()
    fig.subplots_adjust(bottom=0.15)
    fig.text(0.5, 0.02, "CPU frequency: 2GHz | Compiled across valid experiments", ha="center")
    
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=150)
    print(f"Saved plot to {out}")


def plot_no_aggregate(experiments_data: list[tuple[int, list[tuple[float, float, float]]]],
                      event_times: dict[str, list[int]], out: Path, legend: bool, min_legend: bool, total: bool, no_idle: bool):
    """Plot each experiment as a separate line without aggregation."""
    fig, ax = plt.subplots(figsize=(12, 5))
    colors = plt.cm.tab10.colors

    for i, (exp_num, rows) in enumerate(experiments_data):
        if not rows:
            continue
        color = colors[i % len(colors)]
        times_arr = np.array([r[0] for r in rows])
        cons_arr = np.array([r[1] for r in rows])
        cons_label = "total" if total else "consumption"
        
        ax.plot(times_arr, cons_arr, linewidth=1, color=color,
                label=None if min_legend else f"Exp {exp_num} {cons_label}")
        
        if not total and not no_idle:
            idle_arr = np.array([r[2] for r in rows])
            ax.plot(times_arr, idle_arr, linewidth=1, color=color, linestyle=":",
                    label=None if min_legend else f"Exp {exp_num} idle")

        if not total and any(len(r) > 3 and r[3] is not None for r in rows):
            total_rows = [(r[0], r[3]) for r in rows if len(r) > 3 and r[3] is not None]
            if total_rows:
                total_times_arr = np.array([r[0] for r in total_rows])
                total_arr = np.array([r[1] for r in total_rows])
                ax.plot(total_times_arr, total_arr, linewidth=1, color=color, linestyle="--",
                        label=None if min_legend else f"Exp {exp_num} host total")

        if any(len(r) > 4 and r[4] is not None for r in rows):
            activation_rows = [(r[0], r[4]) for r in rows if len(r) > 4 and r[4] is not None]
            if activation_rows:
                activation_times_arr = np.array([r[0] for r in activation_rows])
                activation_arr = np.array([r[1] for r in activation_rows])
                ax.plot(activation_times_arr, activation_arr, linewidth=1, color=color, linestyle="-.",
                        label=None if min_legend else f"Exp {exp_num} activation")

        if any(len(r) > 5 and r[5] is not None for r in rows):
            background_rows = [(r[0], r[5]) for r in rows if len(r) > 5 and r[5] is not None]
            if background_rows:
                background_times_arr = np.array([r[0] for r in background_rows])
                background_arr = np.array([r[1] for r in background_rows])
                ax.plot(background_times_arr, background_arr, linewidth=1, color=color, linestyle=(0, (3, 1, 1, 1)),
                        label=None if min_legend else f"Exp {exp_num} background")

    event_colors = plt.cm.tab10.colors
    for i, (col, times) in enumerate(event_times.items()):
        for j, t in enumerate(times):
            ax.axvline(t, linestyle="--", alpha=0.6, color=event_colors[i % len(event_colors)],
                       label=f"{col} ({t}s)" if j == 0 else None)

    ax.set_xlabel("Elapsed Time (seconds)")
    ax.set_ylabel("Consumption (W)")
    ax.set_title(f"Individual Power Consumption Over Time ({len(experiments_data)} Valid Experiments)")
    ax.grid(alpha=0.25)
    
    if legend:
        ax.legend(fontsize="small", ncol=2)
    elif min_legend:
        from matplotlib.lines import Line2D
        handles = [Line2D([0], [0], color="gray", linewidth=1.5, label="Consumption")]
        if not total and not no_idle:
            handles.append(Line2D([0], [0], color="gray", linewidth=1, linestyle=":", label="Idle"))
        # Check if any experiment has additional data fields
        has_host_total = any(len(r) > 3 and r[3] is not None for _, rows in experiments_data for r in rows)
        has_activation = any(len(r) > 4 and r[4] is not None for _, rows in experiments_data for r in rows)
        has_background = any(len(r) > 5 and r[5] is not None for _, rows in experiments_data for r in rows)
        
        if has_host_total:
            handles.append(Line2D([0], [0], color="gray", linewidth=1, linestyle="--", label="Host Total"))
        if has_activation:
            handles.append(Line2D([0], [0], color="gray", linewidth=1, linestyle="-.", label="Activation"))
        if has_background:
            handles.append(Line2D([0], [0], color="gray", linewidth=1, linestyle=(0, (3, 1, 1, 1)), label="Background"))
            
        event_handles, event_labels = ax.get_legend_handles_labels()
        ax.legend(handles=handles + event_handles, labels=[h.get_label() for h in handles] + event_labels,
                  fontsize="small")

    fig.tight_layout()
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=150)
    print(f"Saved plot to {out}")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data", help="Directory containing timestamps.csv")
    p.add_argument("--input-dir", required=True, help="Directory containing experiment JSON files to plot")
    p.add_argument("--output", default="plots/consumption.png", help="Output image path")
    p.add_argument("--start-column", default="start", help="Column name in timestamps.csv to use as timeslide base (default: start)")
    p.add_argument("--no-aggregate", action="store_true", help="Plot each experiment individually instead of aggregating")
    p.add_argument("--no-legend", action="store_true", help="Omit the legend from the plot")
    p.add_argument("--min-legend", action="store_true", help="Show only event lines and generic series labels in the legend")
    p.add_argument("--total", action="store_true", help="Sum consumption and idle into a single total energy series")
    p.add_argument("--no-idle", action="store_true", help="Omit the idle energy consumption from the plot")
    p.add_argument("--experiments", type=str, help="Comma-separated ranges of experiments to include (e.g., '1-3,5')")
    p.add_argument("--remove-outliers", action="store_true", help="Apply IQR method on experiment means to drop outlier runs")
    p.add_argument("--agg", type=str, choices=["mean", "average", "median", "min", "max"], default="mean", help="Aggregation method (default: mean)")
    args = p.parse_args()

    data_dir = Path(args.data_dir)
    input_dir = Path(args.input_dir)

    if not input_dir.exists():
        raise SystemExit(f"Input directory not found: {input_dir}")

    agg_method = "mean" if args.agg == "average" else args.agg

    start_values, event_times = read_timestamps_csv(data_dir / "timestamps.csv", args.start_column)

    exp_range = parse_experiment_range(args.experiments)
    experiments_data = load_all_experiments(input_dir, start_values, args.total, exp_range)

    if args.remove_outliers:
        experiments_data = remove_outlier_experiments(experiments_data)

    if args.no_aggregate:
        plot_no_aggregate(experiments_data, event_times, Path(args.output),
                          legend=not args.no_legend, min_legend=args.min_legend,
                          total=args.total, no_idle=args.no_idle)
    else:
        agg_data = aggregate_measurements(experiments_data, agg_method)

        for col, times in event_times.items():
            if times:
                print(f"{col} (avg): {np.mean(times):.2f}")

        plot_aggregated(agg_data, event_times, Path(args.output),
                        len(experiments_data), legend=not args.no_legend, min_legend=args.min_legend,
                        total=args.total, no_idle=args.no_idle, agg_method=agg_method)


if __name__ == "__main__":
    main()
