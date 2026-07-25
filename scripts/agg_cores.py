#!/usr/bin/env python3
"""Aggregate per-core proportion_ratio across cores per experiment.

For each experiment, reads per-core JSON files, aligns records by timestamp
index (shortest-list alignment, same as expected.py), averages proportion_ratio
across all cores, and writes {avg_proportion_ratio, timestamp} records to
--output-dir/<exp_num>.json.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path


def load_json(path: Path) -> list[dict]:
    try:
        with open(path) as f:
            return json.load(f)
    except (FileNotFoundError, json.JSONDecodeError):
        return []


def process_experiment(exp_num: int, cores_dir: Path, output_dir: Path) -> None:
    core_dirs = sorted(
        [d for d in cores_dir.iterdir() if d.is_dir() and d.name.isdigit()],
        key=lambda d: int(d.name),
    )

    per_core: list[list[tuple[float, float]]] = []
    for core_dir in core_dirs:
        records = [
            (r["timestamp"], r["proportion_ratio"])
            for r in load_json(core_dir / f"{exp_num}.json")
            if r.get("proportion_ratio") is not None
        ]
        if records:
            per_core.append(sorted(records))

    if not per_core:
        return

    n = min(len(c) for c in per_core)
    if n == 0:
        return

    output = []
    for i in range(n):
        avg_ts    = sum(c[i][0] for c in per_core) / len(per_core)
        avg_ratio = sum(c[i][1] for c in per_core) / len(per_core)
        output.append({"avg_proportion_ratio": avg_ratio, "timestamp": avg_ts})

    output_dir.mkdir(parents=True, exist_ok=True)
    with open(output_dir / f"{exp_num}.json", "w") as f:
        json.dump(output, f)
    print(f"Aggregated cores saved: {output_dir / f'{exp_num}.json'}")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir",   default="data")
    p.add_argument("--output-dir", default=None,
                   help="Output directory (default: <data-dir>/cores/agg)")
    args = p.parse_args()

    data_dir   = Path(args.data_dir)
    output_dir = Path(args.output_dir) if args.output_dir else data_dir / "cores" / "agg"
    cores_dir  = data_dir / "cores"

    exp_nums = sorted(
        {int(f.stem) for d in cores_dir.iterdir()
         if d.is_dir() and d.name.isdigit()
         for f in d.glob("*.json") if f.stem.isdigit()},
    )

    for exp_num in exp_nums:
        process_experiment(exp_num, cores_dir, output_dir)


if __name__ == "__main__":
    main()
