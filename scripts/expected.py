#!/usr/bin/env python3
"""Generate expected-prediction data alongside actual host measurements.

For each experiment, reads per-core coefficient data and host measurements,
computes the prediction constant (S' - S) / S * R, and outputs records of
{consumption, expected, timestamp} to --output-dir.
"""
from __future__ import annotations

import argparse
import csv
import json
import os
from pathlib import Path


def read_timestamps(csv_file: Path) -> list[dict[str, int]]:
    with open(csv_file) as f:
        return [{k: int(v) for k, v in row.items()} for row in csv.DictReader(f)]


def load_json(path: Path) -> list[dict]:
    try:
        with open(path) as f:
            return json.load(f)
    except (FileNotFoundError, json.JSONDecodeError):
        return []


def process_experiment(
    exp_idx: int,
    exp_num: int,
    ts: dict[str, int],
    data_dir: Path,
    output_dir: Path,
) -> None:
    stressor  = ts["stressor"]
    stopped   = ts["stopped"]
    disabled  = ts["disabled"]
    enabled   = ts["enabled"]

    # ── Load and filter host records (stressor <= t <= stopped) ──────────────
    host_records = [
        r for r in load_json(data_dir / "host" / f"{exp_num}.json")
        if stressor <= r["timestamp"] <= stopped
    ]
    if not host_records:
        return

    # R = average consumption outside disabled..enabled window
    outside = [r["consumption"] for r in host_records
                if not (disabled <= r["timestamp"] <= enabled)]
    if not outside:
        return
    R = sum(outside) / len(outside)

    # ── Load core coefficient sums per record ─────────────────────────────────
    # Gather coefficient arrays: core_sums[offset] = coef_sum for each filtered record
    # Each core file has records sorted by timestamp; we align by index after filtering.
    core_dirs = sorted(
        [d for d in (data_dir / "cores").iterdir() if d.is_dir() and d.name.isdigit()],
        key=lambda d: int(d.name),
    )

    # Build list of (timestamp, coef) per core, filtered to stressor..stopped
    per_core: list[list[tuple[float, float]]] = []
    for core_dir in core_dirs:
        records = [
            (r["timestamp"], r["coefficient"])
            for r in load_json(core_dir / f"{exp_num}.json")
            if stressor <= r["timestamp"] <= stopped and r.get("coefficient") is not None
        ]
        per_core.append(sorted(records))

    if not per_core:
        return

    # Aggregate: for each shared timestamp index, sum coefficients across cores
    # Use the shortest list length to stay aligned
    n = min(len(c) for c in per_core)
    if n == 0:
        return

    agg: list[tuple[float, float]] = []  # (avg_timestamp, coef_sum)
    for i in range(n):
        coef_sum = sum(c[i][1] for c in per_core)
        avg_ts   = sum(c[i][0] for c in per_core) / len(per_core)
        agg.append((avg_ts, coef_sum))

    # S  = average coef_sum OUTSIDE disabled..enabled
    s_outside = [s for t, s in agg if not (disabled <= t <= enabled)]
    # S' = average coef_sum INSIDE disabled..enabled
    s_inside  = [s for t, s in agg if disabled <= t <= enabled]

    if not s_outside or not s_inside:
        return

    S  = sum(s_outside) / len(s_outside)
    Sp = sum(s_inside)  / len(s_inside)

    if S == 0:
        return

    delta = (Sp - S) / S * R

    # ── Build output records ──────────────────────────────────────────────────
    output = []
    for r in host_records:
        t = r["timestamp"]
        expected = delta + R if disabled <= t <= enabled else None
        output.append({
            "consumption": r["consumption"],
            "expected":    expected,
            "timestamp":   t,
        })

    output_dir.mkdir(parents=True, exist_ok=True)
    with open(output_dir / f"{exp_num}.json", "w") as f:
        json.dump(output, f)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir",   default="data")
    p.add_argument("--output-dir", default=None,
                   help="Output directory for expected JSON files (default: <data-dir>/expected)")
    args = p.parse_args()

    data_dir   = Path(args.data_dir)
    output_dir = Path(args.output_dir) if args.output_dir else data_dir / "expected"

    timestamps = read_timestamps(data_dir / "timestamps.csv")

    # Derive experiment numbers from existing host files (same logic as extract.sh)
    host_files = sorted(
        [f for f in (data_dir / "host").glob("*.json") if f.stem.isdigit()],
        key=lambda f: int(f.stem),
    )

    for idx, jf in enumerate(host_files):
        if idx >= len(timestamps):
            print(f"Warning: no timestamp row for {jf.name}, skipping")
            continue
        exp_num = int(jf.stem)
        process_experiment(idx, exp_num, timestamps[idx], data_dir, output_dir)
        print(f"Expected data saved: {output_dir / jf.name}")


if __name__ == "__main__":
    main()
