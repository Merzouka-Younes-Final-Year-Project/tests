#!/usr/bin/env python3
# ─────────────────────────────────────────────────────────────────────────────
# metrics.py — Per-core frequency error metrics for per-core-freq-error.sh
#
# Shows SmartWatts' inaccuracy from averaging frequency over all cores instead
# of using the frequency per core. For each experiment row in phases.csv, the
# workload's inferred power is measured in two phases:
#
#   phase 1 (all-min):        every core at the lowest available frequency step
#   phase 2 (max-except-wl):  every core at the highest available step except
#                             the workload core, which stays at the lowest
#
# Because each phase runs its own stress-ng container, the phase's cgroup scope
# (recorded in phases.csv) identifies the PowerReport.csv that covers only that
# phase's execution. Per row we report the mean of each phase, the difference
# mean2 - mean1, and the relative error (mean2 - mean1) / mean1 * 100. An
# aggregate across all experiments is appended: it reports the IQR-trimmed
# robust mean of each phase, of the diff, and of the relative error. The robust
# mean drops outlier phases but does not hide the frequency error — the diffs
# are signed (phase2 - phase1) and share a direction, so no cancellation.
#
# Usage:
#   metrics.py --output-dir <formula-output> --phases <phases.csv> --out <file>
# ─────────────────────────────────────────────────────────────────────────────
import argparse
import csv
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "..", "scripts"))
from stats_utils import robust_mean  # noqa: E402


def load_power(path, start=None, stop=None):
    """Mean of the power column of a PowerReport.csv, optionally windowed by
    timestamp (seconds) to [start, stop)."""
    if not path:
        return None
    vals = []
    if not os.path.isfile(path):
        return None
    with open(path) as f:
        for r in csv.DictReader(f):
            try:
                ts = int(r["timestamp"]) / 1000.0
                power = float(r["power"])
            except (KeyError, ValueError):
                continue
            if start is not None and ts < start:
                continue
            if stop is not None and ts >= stop:
                continue
            vals.append(power)
    return robust_mean(vals) if vals else None


def phase_power_file(output_dir, scope):
    """Locate a scope's PowerReport.csv, tolerating layout changes.

    The scope (e.g. docker-<hash>.scope) may sit at different cgroup paths
    across formula images (v1: sensor-/stress.slice/stress-ng.slice/<scope>;
    xgboost/global-mode: sensor-/system.slice/<scope>). Search the whole output
    dir for a directory named exactly <scope> containing PowerReport.csv, and
    fall back to the historical stress.slice path.
    """
    if not scope:
        return None
    for root, dirs, files in os.walk(output_dir):
        if "PowerReport.csv" not in files:
            continue
        if os.path.basename(root) == scope:
            return os.path.join(root, "PowerReport.csv")
    legacy = os.path.join(
        output_dir, "sensor-", "stress.slice", "stress-ng.slice", scope, "PowerReport.csv"
    )
    return legacy if os.path.isfile(legacy) else None


def fmt(v):
    return "%.4f" % v if v is not None else "n/a"


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--output-dir", required=True, help="inferred PowerReports dir")
    ap.add_argument("--phases", required=True, help="phases.csv (exp, phase1_scope, ..., phase2_scope)")
    ap.add_argument("--out", required=True, help="metrics output file")
    args = ap.parse_args()

    rows = []
    with open(args.phases) as f:
        for row in csv.DictReader(f):
            exp = row.get("exp", "?")
            s1 = row.get("phase1_scope", "").strip()
            s2 = row.get("phase2_scope", "").strip()

            def _ts(key):
                try:
                    return int(row.get(key, ""))
                except (TypeError, ValueError):
                    return None

            p1 = phase_power_file(args.output_dir, s1)
            p2 = phase_power_file(args.output_dir, s2)
            m1 = load_power(p1, _ts("phase1_start"), _ts("phase1_stop"))
            m2 = load_power(p2, _ts("phase2_start"), _ts("phase2_stop"))

            diff = (m2 - m1) if (m1 is not None and m2 is not None) else None
            rel = None
            if diff is not None and m1 not in (None, 0):
                rel = diff / m1 * 100.0

            rows.append({
                "exp": exp,
                "m1": m1, "m2": m2, "diff": diff, "rel": rel,
                "p1": p1, "p2": p2,
            })

    lines = []
    lines.append("=== Per-core frequency error (SmartWatts inferred consumer power) ===")
    lines.append("Phase 1: all cores @ min available freq step")
    lines.append("Phase 2: all cores @ max available freq step, except workload core @ min")
    lines.append("")
    lines.append("exp,phase1_mean_W,phase2_mean_W,diff_W,rel_err_%,phase1_file,phase2_file")
    for r in rows:
        lines.append(
            "%s,%s,%s,%s,%s,%s,%s" % (
                r["exp"], fmt(r["m1"]), fmt(r["m2"]), fmt(r["diff"]), fmt(r["rel"]),
                r["p1"] or "n/a", r["p2"] or "n/a",
            )
        )

    n = len(rows)
    diffs = [r["diff"] for r in rows if r["diff"] is not None]
    rels = [r["rel"] for r in rows if r["rel"] is not None]
    m1s = [r["m1"] for r in rows if r["m1"] is not None]
    m2s = [r["m2"] for r in rows if r["m2"] is not None]

    lines.append("")
    lines.append(f"=== Aggregate (across {n} experiment(s)) ===")
    lines.append("robust_mean(phase1_mean) = %s W" % fmt(robust_mean(m1s) if m1s else None))
    lines.append("robust_mean(phase2_mean) = %s W" % fmt(robust_mean(m2s) if m2s else None))
    lines.append("robust_mean(diff) = %s W" % fmt(robust_mean(diffs) if diffs else None))
    lines.append("robust_mean(rel_err%%) = %s %%" % fmt(robust_mean(rels) if rels else None))
    lines.append("# diff/rel_err use IQR-trimmed robust mean: it drops outlier phases but")
    lines.append("# does NOT hide the frequency error — diffs are signed, so no cancellation.")

    report = "\n".join(lines) + "\n"
    with open(args.out, "w") as f:
        f.write(report)
    print(report)


if __name__ == "__main__":
    main()
