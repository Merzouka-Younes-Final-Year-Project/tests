#!/usr/bin/env python3
"""DVFS experiment plots: energy-diff bar chart and validation overlay."""
from __future__ import annotations

import argparse
import csv
import json
import sys
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np

from plot import COLORS, read_timestamps_csv, parse_experiment_range


def _load_timestamps(data_dir: Path) -> tuple[list[float], dict[str, list[float]]]:
    """Load timestamps CSV with absolute values for all columns."""
    csv_file = data_dir / "timestamps.csv"
    if not csv_file.exists():
        return [], {}
    with open(csv_file) as f:
        reader = csv.DictReader(f)
        rows = list(reader)
        cols = reader.fieldnames or []
    if not rows:
        return [], {}
    start_values = [int(row["start"]) for row in rows]
    absolute = {
        col: [int(row[col]) for row in rows]
        for col in cols
    }
    return start_values, absolute


def _energy_diff(data_dir: Path, output: Path, legend: bool):
    """Bar chart comparing energy at high vs low frequency."""
    start_values, timestamps = _load_timestamps(data_dir)
    if not start_values:
        raise SystemExit("No timestamps found")

    socket_dir = data_dir / "socket"
    high_energies = []
    low_energies = []

    for idx in range(len(start_values)):
        exp_num = idx + 1
        socket_file = socket_dir / f"{exp_num}.json"
        if not socket_file.exists():
            continue

        s1 = timestamps["stressor_1"][idx]
        p1 = timestamps["stopped_1"][idx]
        s2 = timestamps["stressor_2"][idx]
        p2 = timestamps["stopped_2"][idx]

        with open(socket_file) as f:
            records = json.load(f)

        high = [r for r in records if s1 <= r["timestamp"] < p1]
        low  = [r for r in records if s2 <= r["timestamp"] < p2]

        def compute_energy(rows: list[dict]) -> float:
            rows.sort(key=lambda r: r["timestamp"])
            if len(rows) < 2:
                return 0.0
            total = 0.0
            for i in range(len(rows) - 1):
                cd = rows[i + 1].get("core_domain_consumption")
                if cd is None:
                    cd = rows[i + 1].get("core_domain", {}).get("consumption")
                if cd is None:
                    continue
                dt = rows[i + 1]["timestamp"] - rows[i]["timestamp"]
                total += cd * dt
            return total

        e_high = compute_energy(high)
        e_low  = compute_energy(low)
        if e_high > 0 or e_low > 0:
            high_energies.append(e_high)
            low_energies.append(e_low)

    if not high_energies:
        raise SystemExit("No energy data to plot")

    avg_high = np.mean(high_energies)
    avg_low  = np.mean(low_energies)

    fig, ax = plt.subplots(figsize=(6, 5))
    bars = ax.bar(["High frequency", "Low frequency"], [avg_high, avg_low],
                  color=[COLORS[0], COLORS[1]], width=0.5)

    for bar, val in zip(bars, [avg_high, avg_low]):
        ax.text(bar.get_x() + bar.get_width() / 2, bar.get_height() + max(avg_high, avg_low) * 0.02,
                f"{val:.0f}", ha="center", va="bottom", fontsize=10)

    ax.set_ylabel("Energy (µJ)")
    ax.set_title("Energy Comparison: High vs Low Frequency")

    if legend:
        ax.legend()

    fig.tight_layout()
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=150)
    print(f"Saved energy diff plot to {output}")
    plt.close(fig)


def _validation(data_dir: Path, output: Path, no_aggregate: bool, legend: bool):
    """Overlay of consumer power for two phases, time-slid to 0."""
    start_values, timestamps = _load_timestamps(data_dir)
    if not start_values:
        raise SystemExit("No timestamps found")

    consumer_dir = data_dir / "consumer"
    phase_a_data: list[list[dict]] = []  # each element is list of {elapsed, consumption} for one exp
    phase_b_data: list[list[dict]] = []

    for idx in range(len(start_values)):
        exp_num = idx + 1
        consumer_file = consumer_dir / f"{exp_num}.json"
        if not consumer_file.exists():
            continue

        s1 = timestamps["stressor_1"][idx]
        p1 = timestamps["stopped_1"][idx]
        s2 = timestamps["stressor_2"][idx]
        p2 = timestamps["stopped_2"][idx]

        with open(consumer_file) as f:
            records = json.load(f)

        # Aggregate consumer records by timestamp (sum consumptions)
        by_ts: dict[float, float] = {}
        for r in records:
            ts = r.get("timestamp")
            c = r.get("consumption")
            if ts is None or c is None:
                continue
            by_ts[ts] = by_ts.get(ts, 0) + c

        def extract_phase(phase_start: float, phase_stop: float) -> list[dict]:
            rows = []
            for ts, cons in sorted(by_ts.items()):
                if phase_start <= ts < phase_stop:
                    rows.append({"elapsed": ts - phase_start, "consumption": cons})
            return rows

        part_a = extract_phase(s1, p1)
        part_b = extract_phase(s2, p2)

        if part_a:
            phase_a_data.append(part_a)
        if part_b:
            phase_b_data.append(part_b)

    if not phase_a_data and not phase_b_data:
        raise SystemExit("No consumer data to plot")

    fig, ax = plt.subplots(figsize=(12, 5))
    labels = ["Phase A: High freq", "Phase B: Low freq"]

    if no_aggregate:
        linestyles = ["-", "--"]
        for phase_data, color_idx, phase_label in [
            (phase_a_data, 0, labels[0]),
            (phase_b_data, 1, labels[1]),
        ]:
            for j, rows in enumerate(phase_data):
                if not rows:
                    continue
                ts = [r["elapsed"] for r in rows]
                vs = [r["consumption"] for r in rows]
                label = phase_label if not legend and j == 0 else None
                ax.plot(ts, vs, color=COLORS[color_idx], linewidth=0.8,
                        linestyle=linestyles[0],
                        label=label)
    else:
        # Aggregate: bin by elapsed, average across experiments
        def aggregate(phase_data):
            buckets: dict[int, list[float]] = {}
            for rows in phase_data:
                for r in rows:
                    t = round(r["elapsed"])
                    buckets.setdefault(t, []).append(r["consumption"])
            times = sorted(buckets)
            agg = [np.mean(buckets[t]) for t in times]
            return times, agg

        for phase_data, color_idx, phase_label in [
            (phase_a_data, 0, labels[0]),
            (phase_b_data, 1, labels[1]),
        ]:
            if not phase_data:
                continue
            times, agg = aggregate(phase_data)
            ax.plot(times, agg, color=COLORS[color_idx], linewidth=1.5,
                    label=phase_label)
            # IQR
            p25 = [np.percentile(buckets.get(t, [0]), 25) for t, _ in zip(times, agg)]
            p75 = [np.percentile(buckets.get(t, [0]), 75) for t, _ in zip(times, agg)]
            ax.fill_between(times, p25, p75, color=COLORS[color_idx], alpha=0.3)

    ax.axvline(0, color="gray", linestyle="--", linewidth=0.8, alpha=0.6)
    ax.set_xlabel("Elapsed Time (seconds, phase start → 0)")
    ax.set_ylabel("Consumption (µW)")
    ax.set_title("DVFS Validation: Consumer Power Overlay")

    if legend:
        ax.legend(fontsize="small")

    ax.grid(alpha=0.25)
    fig.tight_layout()
    output.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(output, dpi=150)
    print(f"Saved validation plot to {output}")
    plt.close(fig)


def main():
    p = argparse.ArgumentParser(description="DVFS experiment plots")
    sub = p.add_subparsers(dest="mode", required=True)

    # energy-diff
    ed = sub.add_parser("energy-diff")
    ed.add_argument("--data-dir", required=True)
    ed.add_argument("--output", required=True)
    ed.add_argument("--no-legend", action="store_true")

    # validation
    vl = sub.add_parser("validation")
    vl.add_argument("--data-dir", required=True)
    vl.add_argument("--output", required=True)
    vl.add_argument("--no-aggregate", action="store_true")
    vl.add_argument("--no-legend", action="store_true")

    args = p.parse_args()

    data_dir = Path(args.data_dir)
    output = Path(args.output)

    if args.mode == "energy-diff":
        _energy_diff(data_dir, output, not args.no_legend)
    elif args.mode == "validation":
        _validation(data_dir, output, args.no_aggregate, not args.no_legend)


if __name__ == "__main__":
    main()
