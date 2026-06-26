#!/usr/bin/env python3
"""Match consumer records to high/low frequency PID lists and produce merged per-timestamp records."""
from __future__ import annotations

import argparse
import json
from pathlib import Path


def load_pids(path: Path) -> set[int]:
    if not path.exists():
        return set()
    with open(path) as f:
        return {int(line.strip()) for line in f if line.strip().isdigit()}


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data")
    args = p.parse_args()

    data_dir = Path(args.data_dir)
    high_pids = load_pids(data_dir / "high_frequency_pids.txt")
    low_pids = load_pids(data_dir / "low_frequency_pids.txt")
    consumer_dir = data_dir / "consumer"
    consumers_dir = data_dir / "consumers"

    if not consumer_dir.exists():
        return

    consumers_dir.mkdir(parents=True, exist_ok=True)

    for fpath in sorted(consumer_dir.glob("*.json"), key=lambda f: int(f.stem) if f.stem.isdigit() else 0):
        if not fpath.stem.isdigit():
            continue
        with open(fpath) as f:
            records = json.load(f)
        if not records:
            continue

        by_ts: dict[float, dict] = {}
        for rec in records:
            ts = rec.get("timestamp")
            pid = rec.get("pid")
            cons = rec.get("consumption")
            ct = rec.get("core_times_proportion")
            if ts is None or pid is None:
                continue

            entry = by_ts.setdefault(ts, {
                "timestamp": ts,
                "high_frequency_consumption": None,
                "low_frequency_consumption": None,
                "high_core_times_proportions": None,
                "low_core_times_proportions": None,
            })

            if pid in high_pids:
                entry["high_frequency_consumption"] = cons
                entry["high_core_times_proportions"] = ct
            elif pid in low_pids:
                entry["low_frequency_consumption"] = cons
                entry["low_core_times_proportions"] = ct

        merged = list(by_ts.values())
        merged.sort(key=lambda x: x["timestamp"])

        out_path = consumers_dir / fpath.name
        with open(out_path, "w") as f:
            json.dump(merged, f, indent=2)

        print(f"  → {out_path} ({len(merged)} records)")


if __name__ == "__main__":
    main()
