#!/usr/bin/env python3
"""Compute mean overhead of Scaphandre as a percentage of host total consumption.

For each experiment JSON file, computes consumption/total per record and averages
those percentages across all records and experiments.

Usage:
  python scripts/report_overhead.py --input-dir data/overhead
"""
from __future__ import annotations

import argparse
import json
import statistics
from pathlib import Path


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--input-dir", required=True)
    args = p.parse_args()

    input_dir = Path(args.input_dir)
    json_files = sorted(
        (f for f in input_dir.glob("*.json") if f.stem.isdigit()),
        key=lambda f: int(f.stem),
    )
    if not json_files:
        raise SystemExit(f"No numeric JSON files found in {input_dir}")

    all_percentages: list[float] = []
    exp_means: list[float] = []

    for json_file in json_files:
        exp_num = int(json_file.stem)
        with open(json_file) as f:
            data = json.load(f)

        percentages = []
        for item in data:
            cons = item.get("consumption")
            total = item.get("total")
            if cons is None or total is None or total == 0:
                continue
            percentages.append(float(cons) / float(total) * 100)

        if not percentages:
            print(f"Warning: experiment {exp_num} has no valid records, skipping")
            continue

        mean_pct = statistics.mean(percentages)
        exp_means.append(mean_pct)
        all_percentages.extend(percentages)
        print(f"Experiment {exp_num}: overhead={mean_pct:.2f}%  (n={len(percentages)})")

    if not exp_means:
        raise SystemExit("No valid experiments.")

    print(f"\n--- Aggregate Results ({len(exp_means)} experiments) ---")
    print(f"Mean overhead: {statistics.mean(exp_means):.2f}%")


if __name__ == "__main__":
    main()
