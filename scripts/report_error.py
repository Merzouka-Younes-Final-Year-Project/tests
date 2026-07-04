#!/usr/bin/env python3
"""Compute error metrics (relative_change, diff) and Welch's t-test between pre- and post-C-state-enable phases.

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

from stats_utils import robust_mean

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


def read_timestamps_csv(csv_file: Path, columns: list[str]) -> dict[str, list[int]]:
    """Return dict mapping column name -> values from timestamps.csv."""
    import csv
    if not csv_file.exists():
        raise SystemExit(f"File not found: {csv_file}")
    with open(csv_file) as f:
        reader = csv.DictReader(f)
        rows = list(reader)
    if not rows:
        raise SystemExit(f"No data in {csv_file}")
    for col in columns:
        if col not in rows[0]:
            raise SystemExit(f"Error: timestamps.csv must contain a '{col}' column")
    return {col: [int(row[col]) for row in rows] for col in columns}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data")
    p.add_argument("--input-dir", required=True)
    p.add_argument("--iqr-factor", default=1.5, type=float,
                   help="IQR multiplier for outlier removal in robust mean (default: 1.5)")
    p.add_argument("--split-column", default="enabled",
                   help="Column to split samples at (default: enabled)")
    p.add_argument("--before-column", default="start",
                   help="Column marking the start of the before window (default: start)")
    p.add_argument("--after-column", default=None,
                   help="Column marking the end of the after window (default: unset = no upper bound)")
    p.add_argument("--field", default="consumption",
                   help="JSON field name for power consumption values (default: consumption)")
    p.add_argument("--reference", default=None,
                   help="JSON field name for the reference (ground truth) in relative_error (default: same as --field)")
    p.add_argument("--metric", choices=["relative_change", "diff", "welch", "all", "relative_error", "wape"], default="relative_change",
                   help="relative_change: |after_mean - before_mean| / before_mean * 100; diff: after - before; welch: Welch's t-test; all: reports relative_change, diff, and Welch's t-test; relative_error: (reference - field) / reference * 100 averaged across all records, also reports MAPE (absolute value); wape: Weighted Absolute Percentage Error = sum(|ref - field|) / sum(|ref|) * 100")
    args = p.parse_args()

    if args.reference is None:
        args.reference = args.field

    data_dir = Path(args.data_dir)
    input_dir = Path(args.input_dir)

    # relative_error does not use timestamp splitting
    if args.metric == "relative_error":
        json_files = sorted(
            (f for f in input_dir.glob("*.json") if f.stem.isdigit()),
            key=lambda f: int(f.stem),
        )
        if not json_files:
            raise SystemExit(f"No numeric JSON files found in {input_dir}")

        all_errors: list[float] = []
        all_mapes: list[float] = []
        for json_file in json_files:
            exp_num = int(json_file.stem)
            try:
                with open(json_file) as f:
                    data = json.load(f)
            except (json.JSONDecodeError, OSError) as e:
                print(f"Warning: experiment {exp_num} has invalid JSON, skipping")
                continue

            errors = []
            for item in data:
                f1 = item.get(args.field)
                f2 = item.get(args.reference)
                if f1 is None or f2 is None or f2 <= 0:
                    continue
                rel_err = (float(f2) - float(f1)) / float(f2) * 100
                errors.append(rel_err)

            if not errors:
                print(f"Warning: experiment {exp_num} has no valid records, skipping")
                continue

            mean_err = robust_mean(errors, args.iqr_factor)
            mean_mape = robust_mean([abs(e) for e in errors], args.iqr_factor)
            all_errors.append(mean_err)
            all_mapes.append(mean_mape)
            print(f"Experiment {exp_num}: relative_error={mean_err:.2f}%  mape={mean_mape:.2f}%  (n={len(errors)})")

        if not all_errors:
            raise SystemExit("No valid experiments.")
        print(f"\n--- Aggregate Results ({len(all_errors)} experiments) ---")
        print(f"Average signed relative_error: {statistics.mean(all_errors):.2f}%")
        print(f"Average MAPE: {statistics.mean(all_mapes):.2f}%")
        return

    # wape does not use timestamp splitting
    if args.metric == "wape":
        json_files = sorted(
            (f for f in input_dir.glob("*.json") if f.stem.isdigit()),
            key=lambda f: int(f.stem),
        )
        if not json_files:
            raise SystemExit(f"No numeric JSON files found in {input_dir}")

        all_wapes: list[float] = []
        total_abs_diff = 0.0
        total_ref_abs = 0.0
        for json_file in json_files:
            exp_num = int(json_file.stem)
            try:
                with open(json_file) as f:
                    data = json.load(f)
            except (json.JSONDecodeError, OSError) as e:
                print(f"Warning: experiment {exp_num} has invalid JSON, skipping")
                continue

            sum_abs_diff = 0.0
            sum_ref_abs = 0.0
            for item in data:
                f1 = item.get(args.field)
                f2 = item.get(args.reference)
                if f1 is None or f2 is None or f2 <= 0:
                    continue
                sum_abs_diff += abs(float(f2) - float(f1))
                sum_ref_abs += abs(float(f2))

            if sum_ref_abs == 0:
                print(f"Warning: experiment {exp_num} has no valid records, skipping")
                continue

            wape = sum_abs_diff / sum_ref_abs * 100
            all_wapes.append(wape)
            total_abs_diff += sum_abs_diff
            total_ref_abs += sum_ref_abs
            print(f"Experiment {exp_num}: wape={wape:.2f}%  (n={len(data)})")

        if not all_wapes:
            raise SystemExit("No valid experiments.")
        grand_wape = total_abs_diff / total_ref_abs * 100
        print(f"\n--- Aggregate Results ({len(all_wapes)} experiments) ---")
        print(f"WAPE (grand total): {grand_wape:.2f}%")
        print(f"WAPE (average per-experiment): {statistics.mean(all_wapes):.2f}%")
        return

    needed_columns = [args.before_column, args.split_column]
    if args.after_column:
        needed_columns.append(args.after_column)

    ts_data = read_timestamps_csv(data_dir / "timestamps.csv", needed_columns)
    before_values = ts_data[args.before_column]
    split_values = ts_data[args.split_column]
    after_values = ts_data.get(args.after_column) if args.after_column else None

    if len(before_values) != len(split_values):
        raise SystemExit("Mismatch: number of timestamps in columns")

    json_files = sorted(
        (f for f in input_dir.glob("*.json") if f.stem.isdigit()),
        key=lambda f: int(f.stem),
    )
    if not json_files:
        raise SystemExit(f"No numeric JSON files found in {input_dir}")

    relative_changes: list[float] = []
    diffs: list[float] = []

    for ts_idx, json_file in enumerate(json_files):
        exp_num = int(json_file.stem)

        if ts_idx >= len(before_values):
            print(f"Warning: no timestamp row for experiment {exp_num} (file #{ts_idx}), skipping")
            continue

        before_ts = before_values[ts_idx]
        split_ts = split_values[ts_idx]
        split_elapsed = split_ts - before_ts

        after_elapsed = None
        if after_values:
            after_ts = after_values[ts_idx]
            after_elapsed = after_ts - before_ts

        try:
            with open(json_file) as f:
                data = json.load(f)
        except (json.JSONDecodeError, OSError) as e:
            print(f"Warning: experiment {exp_num} has invalid JSON, skipping")
            continue

        before, after = [], []
        for item in data:
            ts = item.get("timestamp")
            cons = item.get(args.field)
            if ts is None or cons is None:
                continue
            elapsed = int(ts) - before_ts
            if elapsed < split_elapsed:
                before.append(float(cons))
            elif after_elapsed is None or elapsed < after_elapsed:
                after.append(float(cons))

        # Welch's t-test requires variance calculation, which needs at least 2 samples
        if len(before) < 2 or len(after) < 2:
            print(f"Warning: experiment {exp_num} lacks enough samples for statistical testing "
                  f"(before: {len(before)}, after: {len(after)}). Skipping.")
            continue

        before_mean = robust_mean(before, args.iqr_factor)
        after_mean  = robust_mean(after, args.iqr_factor)
        
        diff_val = after_mean - before_mean
        diffs.append(diff_val)

        relative_change_val = None
        if before_mean != 0:
            relative_change_val = abs(diff_val) / before_mean * 100
            relative_changes.append(relative_change_val)

        # scipy.stats.ttest_ind with equal_var=False strictly performs Welch's t-test
        t_stat, p_val = stats.ttest_ind(before, after, equal_var=False)

        # -- Formatting Output --
        base_str = f"Experiment {exp_num}: before={before_mean:.4f}  after={after_mean:.4f}"

        if args.metric == "relative_change":
            if relative_change_val is not None:
                print(f"{base_str}  relative_change={relative_change_val:.2f}%")
            else:
                print(f"{base_str}  relative_change=N/A (before_mean is 0)")
        elif args.metric == "diff":
            print(f"{base_str}  diff={diff_val:+.4f}")
        elif args.metric == "welch":
            print(f"{base_str}  t-stat={t_stat:+.4f}  p-value={p_val:.4e}")
        elif args.metric == "all":
            relative_change_str = f"{relative_change_val:.2f}%" if relative_change_val is not None else "N/A"
            print(f"{base_str}  diff={diff_val:+.4f}  relative_change={relative_change_str}  t-stat={t_stat:+.4f}  p-value={p_val:.4e}")

    if not diffs:
        raise SystemExit("No valid experiments to average.")

    # -- Aggregate Reporting --
    print(f"\n--- Aggregate Results ({len(diffs)} experiments) ---")
    if args.metric in ("diff", "all"):
        print(f"Average diff: {statistics.mean(diffs):+.4f}")
    if args.metric in ("relative_change", "all") and relative_changes:
        print(f"Average relative_change: {statistics.mean(relative_changes):.2f}%")
    if args.metric == "welch":
        print("(p-values are per-experiment; averaging them is statistically invalid)")
    # Note: Averaging p-values is statistically invalid, so they are excluded from the aggregate block.

if __name__ == "__main__":
    main()
