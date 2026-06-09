#!/usr/bin/env python3
"""Compute Average MAPE between pre- and post-C-state-enable phases across experiments.

For each experiment JSON file, samples are split at the 'enabled' elapsed timestamp.
The mean consumption before and after are computed, then MAPE is calculated as:
    MAPE = |after_mean - before_mean| / before_mean * 100
The final output is the average MAPE across all experiments.

Usage:
  python scripts/report_mape.py --data-dir data --input-dir data/socket
  python scripts/report_mape.py --data-dir data --input-dir data/consumer
"""
from __future__ import annotations

import argparse
import json
import statistics
from pathlib import Path


def read_lines(path: Path) -> list[str]:
    if not path.exists():
        raise SystemExit(f"File not found: {path}")
    with open(path) as f:
        return [l.strip() for l in f if l.strip()]


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data")
    p.add_argument("--input-dir", required=True)
    p.add_argument("--metric", choices=["mape", "diff"], default="mape",
                   help="mape: Mean Absolute Percentage Error; diff: after_mean - before_mean (signed, in same unit as data)")
    args = p.parse_args()

    data_dir = Path(args.data_dir)
    input_dir = Path(args.input_dir)

    start_timestamps = [int(x) for x in read_lines(data_dir / "start")]
    enabled_elapsed   = [int(x) for x in read_lines(data_dir / "enabled")]

    if len(start_timestamps) != len(enabled_elapsed):
        raise SystemExit("Mismatch: number of start timestamps vs enabled timestamps")

    json_files = sorted(
        (f for f in input_dir.glob("*.json") if f.stem.isdigit()),
        key=lambda f: int(f.stem),
    )
    if not json_files:
        raise SystemExit(f"No numeric JSON files found in {input_dir}")

    # Map experiment numbers to 0-based index using the smallest file number as offset
    min_exp = int(json_files[0].stem)

    mapes: list[float] = []

    for json_file in json_files:
        exp_num = int(json_file.stem)
        idx = exp_num - min_exp  # 0-based index relative to smallest file

        if idx >= len(start_timestamps):
            print(f"Warning: no timestamp for experiment {exp_num}, skipping")
            continue

        start_ts = start_timestamps[idx]
        # enabled_elapsed already stores raw timestamp; convert to elapsed
        enabled_abs = enabled_elapsed[idx]
        split_elapsed = enabled_abs - start_ts

        with open(json_file) as f:
            data = json.load(f)

        before, after = [], []
        for item in data:
            ts = item.get("timestamp")
            cons = item.get("consumption")
            if ts is None or cons is None:
                continue
            elapsed = int(ts) - start_ts
            (before if elapsed < split_elapsed else after).append(float(cons))

        if not before or not after:
            print(f"Warning: experiment {exp_num} has empty before ({len(before)}) "
                  f"or after ({len(after)}) phase, skipping")
            continue

        before_mean = statistics.mean(before)
        after_mean  = statistics.mean(after)

        if args.metric == "mape":
            if before_mean == 0:
                print(f"Warning: experiment {exp_num} before_mean is 0, cannot compute MAPE, skipping")
                continue
            value = abs(after_mean - before_mean) / before_mean * 100
            print(f"Experiment {exp_num}: before_mean={before_mean:.4f}  after_mean={after_mean:.4f}  MAPE={value:.2f}%")
        else:
            value = after_mean - before_mean
            print(f"Experiment {exp_num}: before_mean={before_mean:.4f}  after_mean={after_mean:.4f}  diff={value:+.4f}")

        mapes.append(value)

    if not mapes:
        raise SystemExit("No valid experiments to average.")

    avg = statistics.mean(mapes)
    if args.metric == "mape":
        print(f"\nAverage MAPE across {len(mapes)} experiment(s): {avg:.2f}%")
    else:
        print(f"\nAverage diff across {len(mapes)} experiment(s): {avg:+.4f}")


if __name__ == "__main__":
    main()
