#!/usr/bin/env python3
"""Compute error metrics (MAPE, diff) and Welch's t-test between pre- and post-C-state-enable phases.

For each experiment JSON file, samples are split at the 'enabled' elapsed timestamp.
The mean consumption before and after are computed, and requested metrics are reported.

Usage:
  python scripts/report_error.py --data-dir data --input-dir data/socket --metric all
"""
from __future__ import annotations

import argparse
import json
import statistics
from pathlib import Path

# SciPy is required for Welch's t-test
try:
    from scipy import stats
except ImportError:
    raise SystemExit("Error: The 'scipy' library is required to calculate the Welch's t-test.\n"
                     "Please install it using: pip install scipy")


def read_lines(path: Path) -> list[str]:
    if not path.exists():
        raise SystemExit(f"File not found: {path}")
    with open(path) as f:
        return [l.strip() for l in f if l.strip()]


def read_timestamps_csv(csv_file: Path) -> tuple[list[int], list[int]]:
    """Return (start_values, enabled_elapsed_values) from timestamps.csv."""
    import csv
    if not csv_file.exists():
        raise SystemExit(f"File not found: {csv_file}")
    with open(csv_file) as f:
        reader = csv.DictReader(f)
        rows = list(reader)
    if not rows:
        raise SystemExit(f"No data in {csv_file}")
    if "enabled" not in rows[0]:
        raise SystemExit("Error: timestamps.csv must contain an 'enabled' column")
    starts  = [int(row["start"])   for row in rows]
    enabled = [int(row["enabled"]) for row in rows]
    return starts, enabled


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data")
    p.add_argument("--input-dir", required=True)
    p.add_argument("--metric", choices=["mape", "diff", "welch", "all"], default="mape",
                   help="mape: Mean Absolute Percentage Error; diff: after - before; welch: Welch's t-test; all: reports MAPE, diff, and Welch's t-test")
    args = p.parse_args()

    data_dir = Path(args.data_dir)
    input_dir = Path(args.input_dir)

    start_timestamps, enabled_elapsed = read_timestamps_csv(data_dir / "timestamps.csv")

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
    diffs: list[float] = []

    for json_file in json_files:
        exp_num = int(json_file.stem)
        idx = exp_num - min_exp  # 0-based index relative to smallest file

        if idx >= len(start_timestamps):
            print(f"Warning: no timestamp for experiment {exp_num}, skipping")
            continue

        start_ts = start_timestamps[idx]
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

        # Welch's t-test requires variance calculation, which needs at least 2 samples
        if len(before) < 2 or len(after) < 2:
            print(f"Warning: experiment {exp_num} lacks enough samples for statistical testing "
                  f"(before: {len(before)}, after: {len(after)}). Skipping.")
            continue

        before_mean = statistics.mean(before)
        after_mean  = statistics.mean(after)
        
        diff_val = after_mean - before_mean
        diffs.append(diff_val)

        mape_val = None
        if before_mean != 0:
            mape_val = abs(diff_val) / before_mean * 100
            mapes.append(mape_val)

        # scipy.stats.ttest_ind with equal_var=False strictly performs Welch's t-test
        t_stat, p_val = stats.ttest_ind(before, after, equal_var=False)

        # -- Formatting Output --
        base_str = f"Experiment {exp_num}: before={before_mean:.4f}  after={after_mean:.4f}"

        if args.metric == "mape":
            if mape_val is not None:
                print(f"{base_str}  MAPE={mape_val:.2f}%")
            else:
                print(f"{base_str}  MAPE=N/A (before_mean is 0)")
        elif args.metric == "diff":
            print(f"{base_str}  diff={diff_val:+.4f}")
        elif args.metric == "welch":
            print(f"{base_str}  t-stat={t_stat:+.4f}  p-value={p_val:.4e}")
        elif args.metric == "all":
            mape_str = f"{mape_val:.2f}%" if mape_val is not None else "N/A"
            print(f"{base_str}  diff={diff_val:+.4f}  MAPE={mape_str}  t-stat={t_stat:+.4f}  p-value={p_val:.4e}")

    if not diffs:
        raise SystemExit("No valid experiments to average.")

    # -- Aggregate Reporting --
    print(f"\n--- Aggregate Results ({len(diffs)} experiments) ---")
    if args.metric in ("diff", "all"):
        print(f"Average diff: {statistics.mean(diffs):+.4f}")
    if args.metric in ("mape", "all") and mapes:
        print(f"Average MAPE: {statistics.mean(mapes):.2f}%")
    if args.metric == "welch":
        print("(p-values are per-experiment; averaging them is statistically invalid)")
    # Note: Averaging p-values is statistically invalid, so they are excluded from the aggregate block.

if __name__ == "__main__":
    main()
