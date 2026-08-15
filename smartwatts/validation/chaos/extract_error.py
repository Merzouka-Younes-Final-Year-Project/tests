#!/usr/bin/env python3
# ─────────────────────────────────────────────────────────────────────────────
# extract_error.py — Post-hoc extraction of chaos validation phases
#
# For each validation_busy phase in a chaos run, joins the formula's per-target
# PowerReports (formula-output) against the RAPL reference (sensor-rapl) and
# writes general.sh-style per-phase JSON records:
#
#     {"timestamp": <s>, "consumer_consumption": <sum of consumers, W>,
#      "consumption": <RAPL W - idle baseline, W>}
#
# The idle baseline is the robust mean of RAPL power over the preceding
# validation_idle phase. Output JSONs are consumed by report_error.py / plot.py
# (see extract-error.sh).
#
# Two whole-run comparisons are also produced, covering every bucket of the
# captured span against the RAW RAPL reference:
#
#     validation/containers/  {"timestamp", "consumer_consumption", "consumption"}
#     validation/host/        {"timestamp", "general_consumption", "consumption"}
#
# Idle-capable formula variants report dynamic power only (sensor-global +
# sensor-idle are separate); when a sensor-idle report exists, its power is
# added back to both the container and host sums so the whole-run comparison is
# against raw RAPL. Variants without sensor-idle (v1, per_cpu_inference) are
# compared directly.
# ─────────────────────────────────────────────────────────────────────────────
import argparse
import csv
import glob
import json
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "..", "scripts"))
from stats_utils import robust_mean  # noqa: E402


def load_phases(run_dir):
    """manifest.csv -> {phase_idx: {"type": ..., "start": s, "end": e}}"""
    phases = {}
    path = os.path.join(run_dir, "manifest.csv")
    with open(path) as f:
        for row in csv.DictReader(f):
            idx = int(row["phase_idx"])
            phases[idx] = {
                "type": row["phase_type"],
                "start": int(row["start_ts"]),
                "end": int(row["end_ts"]),
            }
    return phases


def validation_pairs(phases):
    """[(idle_idx, busy_idx), ...] using the nearest preceding validation_idle."""
    pairs = []
    last_idle = None
    for idx in sorted(phases):
        if phases[idx]["type"] == "validation_idle":
            last_idle = idx
        elif phases[idx]["type"] == "validation_busy" and last_idle is not None:
            pairs.append((last_idle, idx))
    return pairs


def load_powerreport(path):
    """PowerReport.csv -> [(timestamp_s, power_w), ...]"""
    rows = []
    if not os.path.isfile(path):
        return rows
    with open(path) as f:
        for r in csv.DictReader(f):
            try:
                rows.append((int(r["timestamp"]) / 1000.0, float(r["power"])))
            except (KeyError, ValueError):
                continue
    return rows


def consumer_powerreports(formula_output):
    """All PowerReport.csv under formula-output except rapl/global/idle targets."""
    files = []
    for p in glob.glob(os.path.join(formula_output, "**", "PowerReport.csv"), recursive=True):
        base = os.path.dirname(p)
        if "rapl" in base or "global" in base or "idle" in base:
            continue
        files.append(p)
    return files


def bucket_mean(series, bucket):
    vals = [v for ts, v in series if bucket <= ts < bucket + 1]
    return sum(vals) / len(vals) if vals else None


def extract_pair(rapl, consumers, idle, busy):
    """Build per-bucket records for one (idle, busy) validation pair."""
    idle_vals = [v for ts, v in rapl if idle["start"] <= ts < idle["end"]]
    if not idle_vals:
        return None
    idle_baseline = robust_mean(idle_vals)
    consumer_series = []
    for path in consumers:
        consumer_series.extend(load_powerreport(path))

    busy_buckets = sorted({int(ts) for ts, _ in consumer_series
                           if busy["start"] <= ts < busy["end"]})
    records = []
    for b in busy_buckets:
        consumer = sum(
            v for ts, v in consumer_series if b <= ts < b + 1
        )
        ref = bucket_mean(rapl, b)
        if ref is None:
            continue
        records.append({
            "timestamp": b,
            "consumer_consumption": consumer,
            "consumption": ref - idle_baseline,
        })
    return records


def extract_overall(rapl, consumer_series, host, idle_series):
    """Whole-run per-bucket records comparing (a) the sum of all consumer scopes
    and (b) the host-level estimate against the raw RAPL reference — covering
    every bucket in the captured span, with NO idle-baseline subtraction.

    Idle-capable formula variants split dynamic power (sensor-global) and idle
    power (sensor-idle); for those, idle_series is added back to both the
    consumer and host sums so the whole-run comparison is against raw RAPL.
    Variants without a sensor-idle report pass an empty idle_series and are
    compared directly.

    Returns (consumer_records, general_records)."""
    if not rapl:
        return [], []
    buckets = sorted({int(ts) for ts, _ in rapl})
    consumer_records = []
    general_records = []
    for b in buckets:
        ref = bucket_mean(rapl, b)
        if ref is None:
            continue
        consumer = sum(v for ts, v in consumer_series if b <= ts < b + 1)
        estimate = sum(v for ts, v in host if b <= ts < b + 1)
        idle = sum(v for ts, v in idle_series if b <= ts < b + 1)
        consumer_records.append({
            "timestamp": b,
            "consumer_consumption": consumer + idle,
            "consumption": ref,
        })
        general_records.append({
            "timestamp": b,
            "general_consumption": estimate + idle,
            "consumption": ref,
        })
    return consumer_records, general_records


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("run_dir", help="chaos run data directory")
    ap.add_argument("--formula-output", default=None,
                    help="dir with PowerReport.csv files (default: <run_dir>/formula-output)")
    ap.add_argument("--output", default=None,
                    help="output dir for per-phase JSONs (default: <run_dir>/validation)")
    args = ap.parse_args()

    run_dir = args.run_dir.rstrip("/")
    formula_output = args.formula_output or os.path.join(run_dir, "formula-output")
    out_dir = args.output or os.path.join(run_dir, "validation")

    if not os.path.isfile(os.path.join(run_dir, "manifest.csv")):
        print(f"ERROR: {run_dir}/manifest.csv not found", file=sys.stderr)
        sys.exit(1)
    if not os.path.isdir(formula_output):
        print(f"ERROR: formula-output not found at {formula_output}", file=sys.stderr)
        sys.exit(1)

    phases = load_phases(run_dir)
    pairs = validation_pairs(phases)
    if not pairs:
        print("No validation_idle/validation_busy pairs found in manifest.csv")
        sys.exit(1)

    rapl = load_powerreport(os.path.join(formula_output, "sensor-rapl", "PowerReport.csv"))
    host = load_powerreport(os.path.join(formula_output, "sensor-global", "PowerReport.csv"))
    idle = load_powerreport(os.path.join(formula_output, "sensor-idle", "PowerReport.csv"))
    consumers = consumer_powerreports(formula_output)
    if not rapl:
        print("WARNING: no RAPL reference records (formula-output/sensor-rapl/PowerReport.csv)", file=sys.stderr)
    if not host:
        print("WARNING: no host-level estimate records (formula-output/sensor-global/PowerReport.csv)", file=sys.stderr)
    if not consumers:
        print("WARNING: no consumer PowerReport files found under formula-output", file=sys.stderr)
    if idle:
        print("  sensor-idle found → adding idle power to container/host whole-run sums")
    else:
        print("  no sensor-idle report → whole-run container/host comparison is direct (v1/per_cpu_inference)")

    os.makedirs(out_dir, exist_ok=True)
    for idle_idx, busy_idx in pairs:
        records = extract_pair(rapl, consumers, phases[idle_idx], phases[busy_idx])
        if records is None:
            print(f"  WARNING: {busy_idx}.json skipped — no RAPL coverage in idle "
                  f"phase {idle_idx} ({phases[idle_idx]['start']}-{phases[idle_idx]['end']})")
            continue
        with open(os.path.join(out_dir, f"{busy_idx}.json"), "w") as f:
            json.dump(records, f)
        n_records = len(records)
        status = "" if n_records else "  WARNING: no records (replay likely truncated)"
        print(f"  → {busy_idx}.json  ({n_records} records, "
              f"idle phase {idle_idx}, baseline window "
              f"{phases[idle_idx]['start']}-{phases[idle_idx]['end']}){status}")

    # Whole-run comparisons (sum of all container scopes vs RAPL, host vs RAPL):
    # covers every bucket of the captured span, not just validation windows.
    # For idle-capable variants, sensor-idle is added to both sums (see
    # extract_overall).
    consumer_series = []
    for path in consumers:
        consumer_series.extend(load_powerreport(path))

    containers_dir = os.path.join(out_dir, "containers")
    host_dir = os.path.join(out_dir, "host")
    os.makedirs(containers_dir, exist_ok=True)
    os.makedirs(host_dir, exist_ok=True)
    cons_records, gen_records = extract_overall(rapl, consumer_series, host, idle)
    if cons_records:
        with open(os.path.join(containers_dir, "1.json"), "w") as f:
            json.dump(cons_records, f)
        print(f"  → containers/1.json  ({len(cons_records)} records, whole run, "
              f"sum of all scopes vs raw RAPL)")
    if gen_records:
        with open(os.path.join(host_dir, "1.json"), "w") as f:
            json.dump(gen_records, f)
        print(f"  → host/1.json  ({len(gen_records)} records, whole run, "
              f"host estimate vs raw RAPL)")


if __name__ == "__main__":
    main()
