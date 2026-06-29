#!/usr/bin/env python3
"""Compute overhead metrics and before/after comparisons for Scaphandre.

For each experiment JSON file containing field and total-field per record,
samples can optionally be split at a timestamp column. Reports overhead
percentage (field/total*100), raw diff (after_mean - before_mean), and/or
relative diff (diff / before_mean).

Usage:
  python scripts/report_overhead.py --input-dir data/overhead
  python scripts/report_overhead.py --data-dir data --input-dir data/overhead --metric all
"""
from __future__ import annotations

import argparse
import json
import statistics
from pathlib import Path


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
    p.add_argument("--total-field", default="total",
                   help="JSON field name for host total power (default: total)")
    p.add_argument("--no-timestamps", action="store_true",
                   help="Skip timestamp-based windowing, average all records")
    p.add_argument("--metric", choices=["percentage", "diff", "relative", "all"], default="percentage",
                   help="percentage: field/total*100; diff: after - before; relative: diff / before; all: reports all three")
    args = p.parse_args()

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

    min_exp = int(json_files[0].stem)

    all_before_pcts: list[float] = []
    all_after_pcts: list[float] = []
    all_diffs: list[float] = []
    all_relatives: list[float] = []

    for json_file in json_files:
        exp_num = int(json_file.stem)

        with open(json_file) as f:
            data = json.load(f)

        if has_timestamps:
            idx = exp_num - min_exp
            if idx >= len(before_values):
                print(f"Warning: no timestamp for experiment {exp_num}, skipping")
                continue

            before_ts = before_values[idx]
            split_ts = split_values[idx]
            split_elapsed = split_ts - before_ts

            after_elapsed = None
            if after_values:
                after_ts = after_values[idx]
                after_elapsed = after_ts - before_ts

            before_values_list = []
            after_values_list = []
            before_pcts = []
            after_pcts = []
            for item in data:
                ts = item.get("timestamp")
                cons = item.get(args.field)
                total = item.get(args.total_field)
                if ts is None or cons is None or total is None or total == 0:
                    continue
                cons_f = float(cons)
                pct = cons_f / float(total) * 100
                elapsed = int(ts) - before_ts
                if elapsed < split_elapsed:
                    before_values_list.append(cons_f)
                    before_pcts.append(pct)
                elif after_elapsed is None or elapsed < after_elapsed:
                    after_values_list.append(cons_f)
                    after_pcts.append(pct)

            if not before_values_list or not after_values_list:
                print(f"Warning: experiment {exp_num} has empty before or after window, skipping")
                continue

            before_mean = statistics.mean(before_values_list)
            after_mean = statistics.mean(after_values_list)
            before_pct_mean = statistics.mean(before_pcts)
            after_pct_mean = statistics.mean(after_pcts)
            diff_val = after_mean - before_mean
            relative_val = diff_val / before_mean if before_mean != 0 else None

            diff_str = f"{diff_val:+.4f}"

            base_str = (f"Experiment {exp_num}: before_pct={before_pct_mean:.2f}%  "
                        f"after_pct={after_pct_mean:.2f}%  "
                        f"before_mean={before_mean:.4f}  after_mean={after_mean:.4f}")

            if args.metric == "percentage":
                print(f"Experiment {exp_num}: before_overhead={before_pct_mean:.2f}%  "
                      f"after_overhead={after_pct_mean:.2f}%")
            elif args.metric == "diff":
                print(f"Experiment {exp_num}: before_mean={before_mean:.4f}  "
                      f"after_mean={after_mean:.4f}  diff={diff_str}")
            elif args.metric == "relative":
                rel_str = f"{relative_val:+.4f}" if relative_val is not None else "N/A"
                print(f"Experiment {exp_num}: before_mean={before_mean:.4f}  "
                      f"after_mean={after_mean:.4f}  relative={rel_str}")
            elif args.metric == "all":
                rel_str = f"{relative_val:+.4f}" if relative_val is not None else "N/A"
                print(f"Experiment {exp_num}: before_overhead={before_pct_mean:.2f}%  "
                      f"after_overhead={after_pct_mean:.2f}%  "
                      f"diff={diff_str}  relative={rel_str}")

            all_before_pcts.append(before_pct_mean)
            all_after_pcts.append(after_pct_mean)
            all_diffs.append(diff_val)
            if relative_val is not None:
                all_relatives.append(relative_val)

        else:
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

            mean_pct = statistics.mean(percentages)
            all_before_pcts.append(mean_pct)
            print(f"Experiment {exp_num}: overhead={mean_pct:.2f}%  (n={len(percentages)})")

    if has_timestamps:
        if not all_diffs:
            raise SystemExit("No valid experiments.")

        print(f"\n--- Aggregate Results ({len(all_diffs)} experiments) ---")
        if args.metric in ("percentage", "all"):
            print(f"Average before_overhead: {statistics.mean(all_before_pcts):.2f}%")
            print(f"Average after_overhead:  {statistics.mean(all_after_pcts):.2f}%")
        if args.metric in ("diff", "all"):
            print(f"Average diff: {statistics.mean(all_diffs):+.4f}")
        if args.metric in ("relative", "all") and all_relatives:
            print(f"Average relative: {statistics.mean(all_relatives):+.4f}")
    else:
        if not all_before_pcts:
            raise SystemExit("No valid experiments.")
        print(f"\n--- Aggregate Results ({len(all_before_pcts)} experiments) ---")
        print(f"Mean overhead: {statistics.mean(all_before_pcts):.2f}%")


if __name__ == "__main__":
    main()
