#!/usr/bin/env python3
"""Compute overhead metrics and before/after comparisons for Scaphandre.

For each experiment JSON file containing field and optionally total-field per
record, samples can be split at a timestamp column. Reports overhead percentage
(field/total*100), raw diff (after_mean - before_mean), and/or relative diff
(diff / before_mean).

Usage:
  python scripts/report_overhead.py --input-dir data/overhead --metrics percentage
  python scripts/report_overhead.py --input-dir data/overhead --metrics diff,relative
  python scripts/report_overhead.py --data-dir data --input-dir data/overhead --metrics percentage,diff
"""
from __future__ import annotations

import argparse
import json
import statistics
from pathlib import Path

from stats_utils import robust_mean


def read_lines(path: Path) -> list[str]:
    if not path.exists():
        return []
    with open(path) as f:
        return [l.strip() for l in f if l.strip()]


def read_timestamps_csv(csv_file: Path, columns: list[str]) -> dict[str, list[int]]:
    import csv
    if not csv_file.exists():
        return {}
    with open(csv_file) as f:
        reader = csv.DictReader(f)
        rows = list(reader)
    if not rows:
        return {}
    for col in columns:
        if col not in rows[0]:
            return {}
    return {col: [int(row[col]) for row in rows] for col in columns}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data")
    p.add_argument("--input-dir", required=True)
    p.add_argument("--split-column", default="enabled",
                   help="Column to split samples at (default: enabled)")
    p.add_argument("--before-column", default="start",
                   help="Column marking the start of the before window (default: start)")
    p.add_argument("--after-column", default=None,
                   help="Column marking the end of the after window (default: unset = no upper bound)")
    p.add_argument("--field", default="consumption",
                   help="JSON field name for scaphandre consumption (default: consumption)")
    p.add_argument("--total-field", default=None,
                   help="JSON field name for host total power (required when 'percentage' in --metrics)")
    p.add_argument("--iqr-factor", default=1.5, type=float,
                   help="IQR multiplier for outlier removal in robust mean (default: 1.5)")
    p.add_argument("--no-timestamps", action="store_true",
                   help="Skip timestamp-based windowing, average all records")
    p.add_argument("--metrics", default="percentage",
                   type=lambda s: [m.strip() for m in s.split(",")],
                   help="Comma-separated: percentage, diff, relative")
    args = p.parse_args()

    valid_metrics = {"percentage", "diff", "relative"}
    for m in args.metrics:
        if m not in valid_metrics:
            p.error(f"Unknown metric '{m}'. Choose from: {', '.join(sorted(valid_metrics))}")

    if "percentage" in args.metrics and args.total_field is None:
        p.error("--total-field is required when 'percentage' is in --metrics")

    data_dir = Path(args.data_dir)
    input_dir = Path(args.input_dir)

    ts_data = {}
    if not args.no_timestamps:
        ts_csv = data_dir / "timestamps.csv"
        needed_columns = [args.before_column, args.split_column]
        if args.after_column:
            needed_columns.append(args.after_column)

        ts_data = read_timestamps_csv(ts_csv, needed_columns)

    if ts_data:
        before_values = ts_data[args.before_column]
        split_values = ts_data[args.split_column]
        after_values = ts_data.get(args.after_column) if args.after_column else None
        has_timestamps = True
    else:
        before_values = split_values = after_values = None
        has_timestamps = False

    json_files = sorted(
        (f for f in input_dir.glob("*.json") if f.stem.isdigit()),
        key=lambda f: int(f.stem),
    )
    if not json_files:
        raise SystemExit(f"No numeric JSON files found in {input_dir}")

    all_before_pcts: list[float] = []
    all_after_pcts: list[float] = []
    all_diffs: list[float] = []
    all_relatives: list[float] = []

    for ts_idx, json_file in enumerate(json_files):
        exp_num = int(json_file.stem)

        try:
            with open(json_file) as f:
                data = json.load(f)
        except (json.JSONDecodeError, OSError) as e:
            print(f"Warning: experiment {exp_num} has invalid JSON, skipping")
            continue

        if has_timestamps:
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

            needs_total = "percentage" in args.metrics

            before_vals = []
            after_vals = []
            before_pcts = []
            after_pcts = []
            for item in data:
                ts = item.get("timestamp")
                cons = item.get(args.field)
                if ts is None or cons is None:
                    continue
                if needs_total:
                    total = item.get(args.total_field)
                    if total is None or total == 0:
                        continue
                    pct = float(cons) / float(total) * 100
                cons_f = float(cons)
                elapsed = int(ts) - before_ts
                if elapsed < split_elapsed:
                    before_vals.append(cons_f)
                    if needs_total:
                        before_pcts.append(pct)
                elif after_elapsed is None or elapsed < after_elapsed:
                    after_vals.append(cons_f)
                    if needs_total:
                        after_pcts.append(pct)

            if not before_vals or not after_vals:
                print(f"Warning: experiment {exp_num} has empty before or after window, skipping")
                continue

            before_mean = robust_mean(before_vals, args.iqr_factor)
            after_mean = robust_mean(after_vals, args.iqr_factor)
            diff_val = after_mean - before_mean
            relative_val = diff_val / before_mean if before_mean != 0 else None
            diff_str = f"{diff_val:+.4f}"
            rel_str = f"{relative_val:+.4f}" if relative_val is not None else "N/A"

            parts = [f"Experiment {exp_num}:"]

            if "percentage" in args.metrics:
                before_pct_mean = robust_mean(before_pcts, args.iqr_factor)
                after_pct_mean = robust_mean(after_pcts, args.iqr_factor)
                parts.append(f"before_overhead={before_pct_mean:.2f}%")
                parts.append(f"after_overhead={after_pct_mean:.2f}%")
                all_before_pcts.append(before_pct_mean)
                all_after_pcts.append(after_pct_mean)

            if "diff" in args.metrics or "relative" in args.metrics:
                parts.append(f"before_mean={before_mean:.4f}")
                parts.append(f"after_mean={after_mean:.4f}")
            if "diff" in args.metrics:
                parts.append(f"diff={diff_str}")
                all_diffs.append(diff_val)
            if "relative" in args.metrics:
                parts.append(f"relative={rel_str}")
                if relative_val is not None:
                    all_relatives.append(relative_val)

            print("  ".join(parts))

        else:
            if "diff" in args.metrics or "relative" in args.metrics:
                print(f"Warning: experiment {exp_num}: 'diff' and 'relative' require timestamps, skipping")
                continue
            if "percentage" not in args.metrics:
                continue
            # No timestamps: original all-records behavior
            percentages = []
            for item in data:
                cons = item.get(args.field)
                total = item.get(args.total_field)
                if cons is None or total is None or total == 0:
                    continue
                percentages.append(float(cons) / float(total) * 100)

            if not percentages:
                print(f"Warning: experiment {exp_num} has no valid records, skipping")
                continue

            mean_pct = robust_mean(percentages, args.iqr_factor)
            all_before_pcts.append(mean_pct)
            print(f"Experiment {exp_num}: overhead={mean_pct:.2f}%  (n={len(percentages)})")

    if has_timestamps:
        have_data = any([
            "diff" in args.metrics and all_diffs,
            "relative" in args.metrics and all_relatives,
            "percentage" in args.metrics and all_before_pcts,
        ])
        if not have_data:
            raise SystemExit("No valid experiments.")

        n_exp = len(all_diffs or all_relatives or all_before_pcts)
        print(f"\n--- Aggregate Results ({n_exp} experiments) ---")
        if "percentage" in args.metrics:
            print(f"Average before_overhead: {statistics.mean(all_before_pcts):.2f}%")
            print(f"Average after_overhead:  {statistics.mean(all_after_pcts):.2f}%")
        if "diff" in args.metrics:
            print(f"Average diff: {statistics.mean(all_diffs):+.4f}")
        if "relative" in args.metrics and all_relatives:
            print(f"Average relative: {statistics.mean(all_relatives):+.4f}")
    else:
        if not all_before_pcts:
            raise SystemExit("No valid experiments.")
        print(f"\n--- Aggregate Results ({len(all_before_pcts)} experiments) ---")
        print(f"Mean overhead: {statistics.mean(all_before_pcts):.2f}%")


if __name__ == "__main__":
    main()
