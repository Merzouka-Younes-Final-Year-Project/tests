#!/usr/bin/env python3
"""DVFS experiment plot: energy-diff bar chart."""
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


def main():
    p = argparse.ArgumentParser(description="DVFS experiment plots")
    sub = p.add_subparsers(dest="mode", required=True)

    ed = sub.add_parser("energy-diff")
    ed.add_argument("--data-dir", required=True)
    ed.add_argument("--output", required=True)
    ed.add_argument("--no-legend", action="store_true")
    ed.add_argument("--no-vertical-legend", action="store_true",
                    help="No-op, accepted for compatibility with plot.py")

    args = p.parse_args()

    data_dir = Path(args.data_dir)
    output = Path(args.output)

    if args.mode == "energy-diff":
        _energy_diff(data_dir, output, not args.no_legend)


if __name__ == "__main__":
    main()
