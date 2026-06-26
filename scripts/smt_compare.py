#!/usr/bin/env python3
"""SMT comparison overlay plot: solo vs SMT pair vs separate cores."""
from __future__ import annotations

import argparse
import json
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np

from plot import (
    COLORS,
    read_timestamps_csv,
    remove_outlier_experiments,
    aggregate_experiments,
    parse_experiment_range,
)


def load_phase_core(data_dir: Path, core_id: int, exp_idx: int,
                    phase_start: float, phase_end: float) -> list[dict]:
    """Load one core's JSON for experiment *by index*, filter [start, end), shift so start→0.

    exp_idx is the 0-based index into the sorted JSON files list (same as timestamps row).
    Returns records with elapsed, consumption, timestamp (absolute), and coefficient.
    """
    core_dir = data_dir / "cores" / str(core_id)
    json_files = sorted(
        [f for f in core_dir.glob("*.json") if f.stem.isdigit()],
        key=lambda f: int(f.stem)
    )
    if exp_idx >= len(json_files):
        return []
    try:
        with open(json_files[exp_idx]) as f:
            data = json.load(f)
    except (json.JSONDecodeError, FileNotFoundError):
        return []

    rows = []
    for item in data:
        ts = item.get("timestamp")
        if ts is None:
            continue
        if ts < phase_start or ts >= phase_end:
            continue
        rows.append({"elapsed": float(ts) - phase_start,
                     "consumption": float(item.get("consumption", 0)),
                     "coefficient": item.get("coefficient"),
                     "timestamp": float(ts)})
    rows.sort(key=lambda x: x["elapsed"])
    return rows


def sum_phase_cores(data_dir: Path, core_ids: list[int], exp_idx: int,
                    phase_start: float, phase_end: float) -> list[dict]:
    """Sum consumption of two cores for an experiment, aligned by timestamp."""
    per_core = []
    for cid in core_ids:
        rows = load_phase_core(data_dir, cid, exp_idx, phase_start, phase_end)
        by_ts: dict[float, list[float]] = {}
        for r in rows:
            by_ts.setdefault(r["elapsed"], []).append(r["consumption"])
        per_core.append(by_ts)

    merged: dict[float, float] = {}
    for elapsed_ts in per_core[0]:
        if elapsed_ts in per_core[1]:
            merged[elapsed_ts] = per_core[0][elapsed_ts][0] + per_core[1][elapsed_ts][0]

    result = [{"elapsed": t, "consumption": v} for t, v in sorted(merged.items())]
    return result


def extract_phases(data_dir: Path, start_values: list[int],
                   timestamps: dict[str, list[int]],
                   wl_core: int, adj_core: int, tgt_core: int,
                   exp_range: set[int]) -> dict[str, list[tuple[int, list[dict]]]]:
    """Return three lists: solo, smt_pair, separate.

    Each list entry is (exp_num, [row, ...]) where row has elapsed & consumption.
    """
    num_exps = len(start_values)
    phases: dict[str, list[tuple[int, list[dict]]]] = {
        "solo": [], "smt_pair": [], "separate": [],
    }

    for idx in range(num_exps):
        exp_num = idx + 1  # 1-based display number
        if exp_range and exp_num not in exp_range:
            continue

        base = float(start_values[idx])
        s1 = base + float(timestamps.get("stressor_1", [0])[idx])
        s2 = base + float(timestamps.get("start_2", [0])[idx])
        s3 = base + float(timestamps.get("start_3", [0])[idx])
        e1 = base + float(timestamps.get("stop_1", [0])[idx])
        e2 = base + float(timestamps.get("stop_2", [0])[idx])
        e3 = base + float(timestamps.get("stop_3", [0])[idx])

        solo = load_phase_core(data_dir, wl_core, idx, s1, e1)
        if solo:
            phases["solo"].append((exp_num, solo))

        pair = sum_phase_cores(data_dir, [wl_core, adj_core], idx, s2, e2)
        if pair:
            phases["smt_pair"].append((exp_num, pair))

        separate = sum_phase_cores(data_dir, [wl_core, tgt_core], idx, s3, e3)
        if separate:
            phases["separate"].append((exp_num, separate))

    return phases


def plot_overlay(agg_data: dict[str, dict], n_exp: int,
                 out: Path, legend: bool, agg_method: str):
    """Plot aggregated overlay of all three phases on one axes."""
    fig, ax = plt.subplots(figsize=(12, 5))
    phase_labels = ["solo", "smt_pair", "separate"]
    display_labels = ["Solo (WL)", "SMT pair (WL + Adjacent)", "Separate cores (WL + Target)"]

    for i, phase in enumerate(phase_labels):
        ad = agg_data.get(phase)
        if not ad or "consumption_agg" not in ad:
            continue
        t = np.array(ad["consumption_times"])
        color = COLORS[i % len(COLORS)]
        label = display_labels[i]
        ax.plot(t, ad["consumption_agg"], color=color, linewidth=1.5, label=f"{label} ({agg_method})")
        ax.fill_between(t, ad["consumption_p25"], ad["consumption_p75"],
                        color=color, alpha=0.3, label=f"{label} IQR")
        ax.fill_between(t, ad["consumption_p5"], ad["consumption_p95"],
                        color=color, alpha=0.1, label=f"{label} 5-95pct")

    ax.axvline(0, color="gray", linestyle="--", linewidth=0.8, alpha=0.6)
    ax.set_xlabel("Elapsed Time (seconds, phase start → 0)")
    ax.set_ylabel("Consumption (µW)")
    ax.set_title(f"SMT Comparison — {n_exp} experiment(s)")
    ax.grid(alpha=0.25)

    if legend:
        ax.legend(fontsize="small")

    fig.tight_layout()
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=150)
    print(f"Saved SMT comparison plot to {out}")
    plt.close(fig)


def plot_no_aggregate(phases: dict[str, list[tuple[int, list[dict]]]],
                      out: Path, legend: bool):
    """Plot individual experiment lines for each phase."""
    fig, ax = plt.subplots(figsize=(12, 5))
    phase_labels = ["solo", "smt_pair", "separate"]
    display_labels = ["Solo (WL)", "SMT pair (WL + Adjacent)", "Separate cores (WL + Target)"]
    linestyles = ["-", "--", "-.", ":"]

    for i, phase in enumerate(phase_labels):
        data = phases.get(phase, [])
        color = COLORS[i % len(COLORS)]
        for j, (exp_num, rows) in enumerate(data):
            pts = [(r["elapsed"], r["consumption"]) for r in rows]
            if not pts:
                continue
            ts, vs = zip(*pts)
            label = f"{display_labels[i]} exp {exp_num}" if not legend and j == 0 else None
            ax.plot(ts, vs, color=color, linewidth=0.8,
                    linestyle=linestyles[j % len(linestyles)],
                    label=label)

    ax.axvline(0, color="gray", linestyle="--", linewidth=0.8, alpha=0.6)
    ax.set_xlabel("Elapsed Time (seconds, phase start → 0)")
    ax.set_ylabel("Consumption (µW)")
    ax.set_title(f"SMT Comparison — Individual Experiments")
    ax.grid(alpha=0.25)

    if legend:
        ax.legend(fontsize="small")

    fig.tight_layout()
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=150)
    print(f"Saved SMT comparison plot to {out}")
    plt.close(fig)


def save_experiment_results(data_dir: Path, start_values: list[int],
                             timestamps: dict[str, list[int]],
                             exp_range: set[int],
                             wl_core: int, adj_core: int, tgt_core: int,
                             output_dir: Path):
    """Save per-experiment JSON with single, adjacent, separate, sums, coefficients.

    Produces one JSON file per experiment in output_dir.
    Each record is keyed by absolute timestamp with nulls for inactive fields.
    """
    output_dir = Path(output_dir)
    output_dir.mkdir(parents=True, exist_ok=True)

    num_exps = len(start_values)
    for idx in range(num_exps):
        exp_num = idx + 1
        if exp_range and exp_num not in exp_range:
            continue

        s1 = float(start_values[idx]) + float(timestamps.get("stressor_1", [0])[idx])
        s2 = float(start_values[idx]) + float(timestamps.get("start_2", [0])[idx])
        s3 = float(start_values[idx]) + float(timestamps.get("start_3", [0])[idx])
        e1 = float(start_values[idx]) + float(timestamps.get("stop_1", [0])[idx])
        e2 = float(start_values[idx]) + float(timestamps.get("stop_2", [0])[idx])
        e3 = float(start_values[idx]) + float(timestamps.get("stop_3", [0])[idx])

        solo_rows = load_phase_core(data_dir, wl_core, idx, s1, e1)
        adj_rows  = load_phase_core(data_dir, adj_core, idx, s2, e2)
        sep_rows  = load_phase_core(data_dir, tgt_core, idx, s3, e3)

        pair_sum = sum_phase_cores(data_dir, [wl_core, adj_core], idx, s2, e2)
        sep_sum  = sum_phase_cores(data_dir, [wl_core, tgt_core], idx, s3, e3)

        pair_sum_by_elapsed = {r["elapsed"]: r["consumption"] for r in pair_sum}
        sep_sum_by_elapsed  = {r["elapsed"]: r["consumption"] for r in sep_sum}

        records = []

        for r in solo_rows:
            records.append({
                "timestamp": r["timestamp"],
                "single": r["consumption"],
                "coefficient_single": r["coefficient"],
                "adjacent": None,
                "coefficient_adjacent": None,
                "sum_adjacent": None,
                "separate": None,
                "coefficient_separate": None,
                "sum_separate": None,
            })

        for r in adj_rows:
            records.append({
                "timestamp": r["timestamp"],
                "single": None,
                "coefficient_single": None,
                "adjacent": r["consumption"],
                "coefficient_adjacent": r["coefficient"],
                "sum_adjacent": pair_sum_by_elapsed.get(r["elapsed"]),
                "separate": None,
                "coefficient_separate": None,
                "sum_separate": None,
            })

        for r in sep_rows:
            records.append({
                "timestamp": r["timestamp"],
                "single": None,
                "coefficient_single": None,
                "adjacent": None,
                "coefficient_adjacent": None,
                "sum_adjacent": None,
                "separate": r["consumption"],
                "coefficient_separate": r["coefficient"],
                "sum_separate": sep_sum_by_elapsed.get(r["elapsed"]),
            })

        records.sort(key=lambda x: x["timestamp"])

        out_path = output_dir / f"expe_{exp_num}.json"
        with open(out_path, "w") as f:
            json.dump(records, f, indent=2)
        print(f"  Saved experiment {exp_num} results → {out_path}")


def main():
    p = argparse.ArgumentParser(description="SMT comparison overlay plot")
    p.add_argument("--data-dir", default="data")
    p.add_argument("--workload-cpu", required=True, type=int)
    p.add_argument("--adjacent-cpu", required=True, type=int)
    p.add_argument("--target-cpu", required=True, type=int)
    p.add_argument("--output", default="plots/experiment_results.png")
    p.add_argument("--no-aggregate", action="store_true")
    p.add_argument("--no-legend", action="store_true")
    p.add_argument("--experiments", type=str)
    p.add_argument("--remove-outliers", action="store_true")
    p.add_argument("--agg", choices=["mean", "average", "median", "min", "max"], default="mean")
    p.add_argument("--experiment-output-dir", type=str,
                   help="Directory to save per-experiment JSON results")
    args = p.parse_args()

    data_dir = Path(args.data_dir)
    if not data_dir.exists():
        raise SystemExit(f"Data directory not found: {data_dir}")

    agg_method = "mean" if args.agg == "average" else args.agg
    start_values, timestamps = read_timestamps_csv(
        data_dir / "timestamps.csv", "start_1"
    )

    exp_range = parse_experiment_range(args.experiments or "")
    phases = extract_phases(
        data_dir, start_values, timestamps,
        args.workload_cpu, args.adjacent_cpu, args.target_cpu,
        exp_range
    )

    if args.remove_outliers:
        for phase in ("solo", "smt_pair", "separate"):
            phases[phase] = remove_outlier_experiments(phases[phase], "consumption")

    if args.experiment_output_dir:
        save_experiment_results(
            data_dir, start_values, timestamps, exp_range,
            args.workload_cpu, args.adjacent_cpu, args.target_cpu,
            args.experiment_output_dir
        )

    if args.no_aggregate:
        plot_no_aggregate(phases, Path(args.output), not args.no_legend)
    else:
        agg_data = {}
        for phase in ("solo", "smt_pair", "separate"):
            if phases[phase]:
                agg_data[phase] = aggregate_experiments(
                    phases[phase], ["consumption"], agg_method
                )
        n_exp = len(phases.get("solo", []))
        plot_overlay(agg_data, n_exp, Path(args.output), not args.no_legend, agg_method)


if __name__ == "__main__":
    main()
