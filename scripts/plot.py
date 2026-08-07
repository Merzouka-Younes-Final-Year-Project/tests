#!/usr/bin/env python3
"""Plot aggregated measurements vs time from multiple experiment JSON files."""
from __future__ import annotations

import argparse
import csv
import json
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np

COLORS = plt.cm.tab10.colors


def parse_experiment_range(range_str: str) -> set[int]:
    if not range_str:
        return set()
    result = set()
    for part in range_str.split(','):
        if '-' in part:
            start, end = map(int, part.split('-'))
            result.update(range(start, end + 1))
        else:
            result.add(int(part))
    return result


def read_timestamps_csv(csv_file: Path, start_col: str = "start") -> tuple[list[int], dict[str, list[int]]]:
    if not csv_file.exists():
        return [], {}
    with open(csv_file) as f:
        reader = csv.DictReader(f)
        rows = list(reader)
        cols = reader.fieldnames or []
    if not rows or start_col not in cols:
        return [], {}
    start_values = []
    for row in rows:
        try:
            start_values.append(int(row[start_col]))
        except (KeyError, ValueError):
            start_values.append(None)
    elapsed = {}
    for col in cols:
        if col == start_col:
            continue
        vals: list[int] = []
        for i, row in enumerate(rows):
            if start_values[i] is None:
                vals = []
                break
            try:
                elapsed_s = int(row[col]) - start_values[i]
            except (KeyError, ValueError, TypeError):
                vals = []
                break
            if elapsed_s < 0:
                vals = []
                break
            vals.append(elapsed_s)
        if vals:
            elapsed[col] = vals
    return start_values, elapsed


def read_phase_starts(csv_file: Path) -> dict[int, int]:
    """timestamps.csv phase_idx -> start, for phase-index-keyed alignment."""
    if not csv_file.exists():
        return {}
    result = {}
    with open(csv_file) as f:
        for row in csv.DictReader(f):
            try:
                result[int(row["phase_idx"])] = int(row["start"])
            except (KeyError, ValueError):
                continue
    return result


def load_experiment(json_file: Path, start_ts: int, metrics: list[str],
                    unfold: bool = False) -> list[dict]:
    """Load one experiment JSON; return list of {elapsed, metric: value} dicts."""
    try:
        with open(json_file) as f:
            data = json.load(f)
    except (json.JSONDecodeError, FileNotFoundError):
        return []
    rows = []
    for item in data:
        ts = item.get("timestamp")
        if ts is None:
            continue
        row = {"elapsed": float(int(ts)) if unfold else float(int(ts) - start_ts)}
        for m in metrics:
            v = item.get(m)
            if v is not None:
                row[m] = float(v)
        if len(row) > 1:  # has at least one metric
            rows.append(row)
    rows.sort(key=lambda x: x["elapsed"])
    return rows


def load_all_experiments(input_dir: Path, start_values: list[int], metrics: list[str],
                         exp_range: set[int], phase_starts: dict[int, int] | None = None,
                         unfold: bool = False) -> list[tuple[int, list[dict]]]:
    if not start_values and not phase_starts:
        raise SystemExit("No start timestamps found in timestamps file")
    json_files = sorted(
        [f for f in input_dir.glob("*.json") if f.stem.isdigit()],
        key=lambda f: int(f.stem)
    )
    if exp_range:
        json_files = [f for f in json_files if int(f.stem) in exp_range]
    results = []
    for idx, jf in enumerate(json_files):
        start = None
        if phase_starts:
            start = phase_starts.get(int(jf.stem))
        if start is None and idx < len(start_values):
            start = start_values[idx]
        if start is None:
            print(f"Warning: no start timestamp for {jf.name}, skipping")
            continue
        rows = load_experiment(jf, start, metrics, unfold=unfold)
        if rows:
            results.append((int(jf.stem), rows))
    return results


def remove_outlier_experiments(experiments_data: list[tuple[int, list[dict]]],
                                primary: str) -> list[tuple[int, list[dict]]]:
    if not experiments_data:
        return []
    means = [np.mean([r[primary] for r in rows if primary in r]) for _, rows in experiments_data]
    Q1, Q3 = np.percentile(means, [25, 75])
    IQR = Q3 - Q1
    lo, hi = Q1 - 1.5 * IQR, Q3 + 1.5 * IQR
    filtered = []
    for (exp_num, rows), m in zip(experiments_data, means):
        if lo <= m <= hi:
            filtered.append((exp_num, rows))
        else:
            print(f"Removed outlier Experiment {exp_num} (mean {primary}: {m:.2f})")
    return filtered


def aggregate_experiments(experiments_data: list[tuple[int, list[dict]]],
                           metrics: list[str], agg_method: str) -> dict:
    agg_fn = {"mean": np.mean, "average": np.mean, "median": np.median,
               "min": np.min, "max": np.max}.get(agg_method, np.mean)
    buckets: dict[int, dict[str, list[float]]] = {}
    for _, rows in experiments_data:
        for row in rows:
            t = round(row["elapsed"])
            b = buckets.setdefault(t, {})
            for m in metrics:
                if m in row:
                    b.setdefault(m, []).append(row[m])
    times = sorted(buckets)
    result: dict = {"times": times}
    for m in metrics:
        vals = [buckets[t].get(m) for t in times]
        present = [t for t, v in zip(times, vals) if v]
        vs = [v for v in vals if v]
        if not vs:
            continue
        result[f"{m}_times"] = present
        result[f"{m}_agg"]   = [agg_fn(v) for v in vs]
        result[f"{m}_p5"]    = [np.percentile(v,  5) for v in vs]
        result[f"{m}_p25"]   = [np.percentile(v, 25) for v in vs]
        result[f"{m}_p75"]   = [np.percentile(v, 75) for v in vs]
        result[f"{m}_p95"]   = [np.percentile(v, 95) for v in vs]
    return result


def _add_event_lines(ax, event_times: dict[str, list[int]], color_offset: int = 0,
                     legend: bool = True):
    for i, (col, times) in enumerate(event_times.items()):
        if times:
            avg = np.mean(times)
            ax.axvline(avg, linestyle="--",
                       color=COLORS[(i + color_offset) % len(COLORS)],
                       label=f"{col} ({avg:.0f}s)" if legend else None)


def plot_aggregated(agg_data: dict, metrics: list[str], event_times: dict,
                    out: Path, n_exp: int, legend: bool, min_legend: bool,
                    agg_method: str, ylabel: str, unfold: bool = False,
                    no_vertical_legend: bool = False):
    if not agg_data:
        raise SystemExit("No data to plot.")
    fig, ax = plt.subplots(figsize=(12, 5))
    drawn = []
    for i, m in enumerate(metrics):
        if f"{m}_agg" not in agg_data:
            continue
        t = np.array(agg_data[f"{m}_times"])
        color = COLORS[i % len(COLORS)]
        label = m.capitalize()
        ax.plot(t, agg_data[f"{m}_agg"], color=color, linewidth=1.5,
                label=None if min_legend else f"{label} ({agg_method})")
        ax.fill_between(t, agg_data[f"{m}_p25"], agg_data[f"{m}_p75"],
                        color=color, alpha=0.3,
                        label=None if min_legend else "IQR (25-75)")
        ax.fill_between(t, agg_data[f"{m}_p5"], agg_data[f"{m}_p95"],
                        color=color, alpha=0.1,
                        label=None if min_legend else "5-95th pct")
        drawn.append((color, label))

    if not unfold:
        _add_event_lines(ax, event_times, color_offset=len(metrics),
                         legend=not no_vertical_legend)
    ax.set_xlabel("Timestamp (seconds)" if unfold else "Elapsed Time (seconds)")
    ax.set_ylabel(ylabel)
    ax.set_title(f"{agg_method.capitalize()} Over Time ({n_exp} experiments)")
    ax.grid(alpha=0.25)

    if legend:
        ax.legend()
    elif min_legend:
        from matplotlib.lines import Line2D
        handles = [Line2D([0], [0], color=c, linewidth=1.5, label=l) for c, l in drawn]
        ev_handles, _ = ax.get_legend_handles_labels()
        ax.legend(handles=handles + ev_handles, fontsize="small")

    fig.tight_layout()
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=150)
    print(f"Saved plot to {out}")
    plt.close(fig)


def plot_no_aggregate(experiments_data: list[tuple[int, list[dict]]], metrics: list[str],
                      event_times: dict, out: Path, legend: bool, min_legend: bool,
                      ylabel: str, unfold: bool = False,
                      no_vertical_legend: bool = False,
                      no_color_by_metric: bool = False):
    fig, ax = plt.subplots(figsize=(12, 5))
    linestyles = ["-", "--", "-.", ":"]

    if no_color_by_metric:
        for i, (exp_num, rows) in enumerate(experiments_data):
            color = COLORS[i % len(COLORS)]
            for j, m in enumerate(metrics):
                pts = [(r["elapsed"], r[m]) for r in rows if m in r]
                if not pts:
                    continue
                ts, vs = zip(*pts)
                ax.plot(ts, vs, color=color, linewidth=1,
                        linestyle=linestyles[j % len(linestyles)],
                        label=None if min_legend else f"Exp {exp_num} {m}")
    else:
        for j, m in enumerate(metrics):
            color = COLORS[j % len(COLORS)]
            first = True
            for i, (exp_num, rows) in enumerate(experiments_data):
                pts = [(r["elapsed"], r[m]) for r in rows if m in r]
                if not pts:
                    continue
                ts, vs = zip(*pts)
                ax.plot(ts, vs, color=color, linewidth=1,
                        linestyle=linestyles[j % len(linestyles)],
                        label=None if min_legend else (m.capitalize() if first else None))
                first = False

    if not unfold:
        _add_event_lines(ax, event_times, color_offset=len(experiments_data),
                         legend=not no_vertical_legend)
    ax.set_xlabel("Timestamp (seconds)" if unfold else "Elapsed Time (seconds)")
    ax.set_ylabel(ylabel)
    ax.set_title(f"Individual Over Time ({len(experiments_data)} experiments)")
    ax.grid(alpha=0.25)

    if legend:
        ax.legend(fontsize="small", ncol=2)
    elif min_legend:
        from matplotlib.lines import Line2D
        linestyles = ["-", "--", "-.", ":"]
        handles = [Line2D([0], [0], color="gray", linewidth=1,
                          linestyle=linestyles[j % len(linestyles)], label=m.capitalize())
                   for j, m in enumerate(metrics)]
        ev_handles, _ = ax.get_legend_handles_labels()
        ax.legend(handles=handles + ev_handles, fontsize="small")

    fig.tight_layout()
    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=150)
    print(f"Saved plot to {out}")
    plt.close(fig)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data-dir", default="data")
    p.add_argument("--input-dir", required=True)
    p.add_argument("--output", default="plots/consumption.png")
    p.add_argument("--metrics", default="consumption",
                   help="Comma-separated metrics to plot (default: consumption)")
    p.add_argument("--y-label", default=None,
                   help="Y-axis label. Defaults to metric name (single) or 'Y values' (multiple)")
    p.add_argument("--start-column", default="start")
    p.add_argument("--no-aggregate", action="store_true")
    p.add_argument("--no-legend", action="store_true")
    p.add_argument("--min-legend", action="store_true")
    p.add_argument("--experiments", type=str)
    p.add_argument("--remove-outliers", action="store_true")
    p.add_argument("--agg", choices=["mean", "average", "median", "min", "max"], default="mean")
    p.add_argument("--unfold", action="store_true",
                   help="Plot raw timestamps instead of elapsed time; skips time sliding and event lines")
    p.add_argument("--no-vertical-legend", action="store_true",
                   help="Omit vertical event lines from the legend")
    p.add_argument("--no-color-by-metric", action="store_true",
                   help="With --no-aggregate: color by experiment instead of by metric")
    args = p.parse_args()

    if args.no_color_by_metric and not args.no_aggregate:
        print("Warning: --no-color-by-metric has no effect without --no-aggregate, ignoring")
        args.no_color_by_metric = False

    input_dir = Path(args.input_dir)
    if not input_dir.exists():
        raise SystemExit(f"Input directory not found: {input_dir}")

    metrics = [m.strip() for m in args.metrics.split(",") if m.strip()]
    ylabel = args.y_label or (metrics[0].capitalize() if len(metrics) == 1 else "Y values")
    agg_method = "mean" if args.agg == "average" else args.agg

    start_values, event_times = read_timestamps_csv(
        Path(args.data_dir) / "timestamps.csv", args.start_column
    )
    phase_starts = read_phase_starts(Path(args.data_dir) / "timestamps.csv")
    exp_range = parse_experiment_range(args.experiments or "")
    experiments_data = load_all_experiments(input_dir, start_values, metrics, exp_range,
                                            phase_starts=phase_starts, unfold=args.unfold)

    if args.remove_outliers:
        experiments_data = remove_outlier_experiments(experiments_data, metrics[0])

    if args.no_aggregate:
        plot_no_aggregate(experiments_data, metrics, event_times,
                          Path(args.output), not args.no_legend, args.min_legend, ylabel,
                          unfold=args.unfold,
                          no_vertical_legend=args.no_vertical_legend,
                          no_color_by_metric=args.no_color_by_metric)
    else:
        agg_data = aggregate_experiments(experiments_data, metrics, agg_method)
        for col, times in event_times.items():
            if times:
                print(f"{col} (avg): {np.mean(times):.2f}")
        plot_aggregated(agg_data, metrics, event_times, Path(args.output),
                        len(experiments_data), not args.no_legend, args.min_legend,
                        agg_method, ylabel, unfold=args.unfold,
                        no_vertical_legend=args.no_vertical_legend)


if __name__ == "__main__":
    main()
