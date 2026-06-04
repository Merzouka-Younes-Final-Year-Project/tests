#!/usr/bin/env python3
"""Plot consumption vs time from a JSON array file and mark C-states events.

Usage:
  python scripts/plot_consumption.py --input data/consumer.json --enabled data/enabled --disabled data/disabled --output consumption.png
"""
from __future__ import annotations

import argparse
import json
import re
from datetime import datetime
from pathlib import Path
from typing import Optional

import matplotlib.dates as mdates
import matplotlib.pyplot as plt


def read_timestamp_from_file(path: Path) -> Optional[int]:
    if not path.exists():
        return None
    text = path.read_text()
    m = re.search(r"(\d{9,12})", text)
    if not m:
        return None
    return int(m.group(1))


def load_measurements(path: Path):
    data = json.loads(path.read_text())
    rows = []
    for item in data:
        ts = item.get("timestamp")
        cons = item.get("consumption")
        if ts is None or cons is None:
            continue
        rows.append((float(ts), float(cons)))
    rows.sort(key=lambda x: x[0])
    return rows


def plot(rows, enabled_ts: Optional[int], disabled_ts: Optional[int], out: Path):
    if not rows:
        raise SystemExit("No data points found to plot.")

    times = [datetime.fromtimestamp(r[0]) for r in rows]
    values = [r[1] for r in rows]

    fig, ax = plt.subplots(figsize=(12, 5))
    ax.plot(times, values, marker=".", linewidth=1)

    # format x-axis nicely
    locator = mdates.AutoDateLocator()
    formatter = mdates.ConciseDateFormatter(locator)
    ax.xaxis.set_major_locator(locator)
    ax.xaxis.set_major_formatter(formatter)

    if enabled_ts is not None:
        ax.axvline(datetime.fromtimestamp(enabled_ts), color="green", linestyle="--", label="C-states enabled")
    if disabled_ts is not None:
        ax.axvline(datetime.fromtimestamp(disabled_ts), color="red", linestyle="--", label="C-states disabled")

    ax.set_xlabel("Time")
    ax.set_ylabel("Consumption")
    ax.set_title("Power consumption over time")
    ax.grid(alpha=0.25)
    ax.legend()

    # caption mentioning CPU freq
    fig.tight_layout()
    fig.subplots_adjust(bottom=0.18)
    fig.text(0.5, 0.02, "CPU frequency: 2GHz", ha="center")

    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=150)
    print(f"Saved plot to {out}")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--input", default="data/consumer.json", help="JSON file with array of measurements")
    p.add_argument("--enabled", default="data/enabled", help="File containing enabled timestamp")
    p.add_argument("--disabled", default="data/disabled", help="File containing disabled timestamp")
    p.add_argument("--output", default="plots/consumption.png", help="Output image path")
    args = p.parse_args()

    input_path = Path(args.input)
    if not input_path.exists():
        raise SystemExit(f"Input file not found: {input_path}")

    rows = load_measurements(input_path)
    enabled_ts = read_timestamp_from_file(Path(args.enabled))
    disabled_ts = read_timestamp_from_file(Path(args.disabled))

    plot(rows, enabled_ts, disabled_ts, Path(args.output))


if __name__ == "__main__":
    main()
