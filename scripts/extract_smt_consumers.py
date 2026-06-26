#!/usr/bin/env python3
"""Match consumer records to workload/adjacent/separate PID lists and produce merged per-timestamp records with SWA/SWS."""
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
    wl_pids = load_pids(data_dir / "workload_pids.txt")
    adj_pids = load_pids(data_dir / "adjacent_pids.txt")
    sep_pids = load_pids(data_dir / "separate_pids.txt")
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
                "workload_consumption": None,
                "adjacent_consumption": None,
                "separate_consumption": None,
                "workload_core_times_proportions": None,
                "adjacent_core_times_proportions": None,
                "separate_core_times_proportions": None,
                "swa": None,
                "sws": None,
            })

            if pid in wl_pids:
                entry["workload_consumption"] = cons
                entry["workload_core_times_proportions"] = ct
            elif pid in adj_pids:
                entry["adjacent_consumption"] = cons
                entry["adjacent_core_times_proportions"] = ct
            elif pid in sep_pids:
                entry["separate_consumption"] = cons
                entry["separate_core_times_proportions"] = ct

        # Compute SWA and SWS
        for e in by_ts.values():
            if e["workload_consumption"] is not None and e["adjacent_consumption"] is not None:
                e["swa"] = e["workload_consumption"] + e["adjacent_consumption"]
            if e["workload_consumption"] is not None and e["separate_consumption"] is not None:
                e["sws"] = e["workload_consumption"] + e["separate_consumption"]

        merged = list(by_ts.values())
        merged.sort(key=lambda x: x["timestamp"])

        out_path = consumers_dir / fpath.name
        with open(out_path, "w") as f:
            json.dump(merged, f, indent=2)

        print(f"  → {out_path} ({len(merged)} records)")


if __name__ == "__main__":
    main()
