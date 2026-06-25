#!/usr/bin/env python3
"""Validate that per-core consumption sums match the core-domain (or socket) reference."""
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


def process_experiment(exp_num: int, data_dir: Path, output_dir: Path) -> None:
    cores_dir = data_dir / "cores"
    core_dirs = sorted(
        [d for d in cores_dir.iterdir() if d.is_dir() and d.name.isdigit()],
        key=lambda d: int(d.name),
    )

    # Sum consumption per second bucket across all cores
    buckets: dict[int, float] = {}
    for core_dir in core_dirs:
        for r in load_json(core_dir / f"{exp_num}.json"):
            if r.get("consumption") is None:
                continue
            t = round(float(r["timestamp"]))
            buckets[t] = buckets.get(t, 0.0) + float(r["consumption"])

    if not buckets:
        return

    # Build nearest-second lookup from socket records
    socket_records = load_json(data_dir / "socket" / f"{exp_num}.json")
    socket_map: dict[int, dict] = {round(float(r["timestamp"])): r for r in socket_records}
    socket_times = sorted(socket_map)

    def nearest_socket(t: int) -> dict | None:
        if not socket_times:
            return None
        closest = min(socket_times, key=lambda s: abs(s - t))
        return socket_map[closest] if abs(closest - t) <= 1 else None

    output = []
    for t in sorted(buckets):
        rec = nearest_socket(t)
        if rec is None:
            continue
        cd = rec.get("core_domain_consumption")
        if cd is not None:
            reference, source = float(cd), "core_domain"
        else:
            reference, source = float(rec["consumption"]), "socket"
        output.append({
            "timestamp": t,
            "cores_sum": buckets[t],
            "reference": reference,
            "reference_source": source,
        })

    if not output:
        return

    output_dir.mkdir(parents=True, exist_ok=True)
    with open(output_dir / f"{exp_num}.json", "w") as f:
        json.dump(output, f)
    print(f"Cores-sum validation saved: {output_dir / f'{exp_num}.json'}")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data")
    args = p.parse_args()

    data_dir = Path(args.data_dir)
    output_dir = data_dir / "cores_sum"
    cores_dir = data_dir / "cores"

    if not cores_dir.exists():
        return

    exp_nums = sorted({
        int(f.stem)
        for d in cores_dir.iterdir()
        if d.is_dir() and d.name.isdigit()
        for f in d.glob("*.json") if f.stem.isdigit()
    })

    for exp_num in exp_nums:
        process_experiment(exp_num, data_dir, output_dir)


if __name__ == "__main__":
    main()
