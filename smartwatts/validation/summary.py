#!/usr/bin/env python3
# ─────────────────────────────────────────────────────────────────────────────
# summary.py — Top-level aggregate summary across formula versions
#
# Reads each results/<SYSTEM>/<tag>/metrics file produced by the validation
# scenarios and builds a comparison table across all versions (tags). Only the
# aggregate blocks are used; per-experiment rows are ignored. Writes
# summary.csv (machine-readable) and summary.md (Markdown) at the top of the
# results dir, and prints an aligned table to stdout.
#
# Usage:
#   summary.py --scenario {per-core-freq-error|general|chaos} --results-dir <dir>
# ─────────────────────────────────────────────────────────────────────────────
import argparse
import csv
import re
import sys
from pathlib import Path

NA = "n/a"

# ── per-core-freq-error ───────────────────────────────────────────────────────
# Aggregate block `=== Aggregate (...) ===` with `key = value unit` lines, e.g.:
#   robust_mean(phase1_mean) = 0.4549 W
#   mean(rel_err%) = 46.56 %
PER_CORE_COLUMNS = [
    "phase1_mean_W",
    "phase2_mean_W",
    "mean_diff_W",
    "median_diff_W",
    "robust_mean_diff_W",
    "mean_rel_err_%",
    "median_rel_err_%",
    "robust_mean_rel_err_%",
]
PER_CORE_KEYS = {
    "robust_mean(phase1_mean)": "phase1_mean_W",
    "robust_mean(phase2_mean)": "phase2_mean_W",
    "mean(diff)": "mean_diff_W",
    "median(diff)": "median_diff_W",
    "robust_mean(diff)": "robust_mean_diff_W",
    "mean(rel_err%)": "mean_rel_err_%",
    "median(rel_err%)": "median_rel_err_%",
    "robust_mean(rel_err%)": "robust_mean_rel_err_%",
}


def parse_per_core(lines):
    out = {}
    in_agg = False
    for line in lines:
        if line.startswith("=== Aggregate"):
            in_agg = True
            continue
        if not in_agg or not line.strip():
            continue
        m = re.match(r"^([A-Za-z_][A-Za-z0-9_()%]*) = ([-+0-9.eE]+|n/a)(?:\s+\S+)?$", line.strip())
        if m and m.group(1) in PER_CORE_KEYS:
            out[PER_CORE_KEYS[m.group(1)]] = m.group(2)
    return out

# ── general ───────────────────────────────────────────────────────────────────
# Single aggregate block with unique lines, e.g.:
#   Mean overhead: 105.75%
#   Average signed relative_error: -5.73%
#   WAPE (grand total): 10.30%
GENERAL_COLUMNS = [
    "overhead_%",
    "signed_rel_err_%",
    "mape_%",
    "wape_grand_%",
    "wape_avg_%",
]
GENERAL_KEYS = {
    "Mean overhead": "overhead_%",
    "Average signed relative_error": "signed_rel_err_%",
    "Average MAPE": "mape_%",
    "WAPE (grand total)": "wape_grand_%",
    "WAPE (average per-experiment)": "wape_avg_%",
}


def parse_general(lines):
    out = {}
    for line in lines:
        m = re.match(r"^([^:]+):\s*([-+0-9.eE]+)%\s*$", line.strip())
        if m and m.group(1).strip() in GENERAL_KEYS:
            out[GENERAL_KEYS[m.group(1).strip()]] = m.group(2)
    return out

# ── chaos ────────────────────────────────────────────────────────────────────
# Repeated sections `=== <name> ===`, each with an aggregate block:
#   --- Aggregate Results (N experiments) ---
#   Average signed relative_error: X%  /  Average MAPE: X%
#   WAPE (grand total): X%  /  WAPE (average per-experiment): X%
#   Mean overhead: X%
# Section names repeat across general / overall / overall-host, so values are
# resolved section-scoped.
CHAOS_COLUMNS = [
    "overhead_%",
    "rel_err_%",
    "mape_%",
    "wape_grand_%",
    "wape_avg_%",
    "general_rel_err_%",
    "general_mape_%",
    "general_wape_grand_%",
    "general_wape_avg_%",
    "overall_rel_err_%",
    "overall_mape_%",
    "overall_wape_grand_%",
    "overall_wape_avg_%",
    "overall_host_rel_err_%",
    "overall_host_mape_%",
    "overall_host_wape_grand_%",
    "overall_host_wape_avg_%",
]


def parse_chaos(lines):
    sections = {}
    cur = None
    for line in lines:
        m = re.match(r"^=== (.+) ===$", line.strip())
        if m:
            cur = m.group(1)
            sections.setdefault(cur, [])
            continue
        if cur is not None:
            sections[cur].append(line)

    def agg_vals(section_lines):
        in_agg = False
        vals = {}
        for line in section_lines:
            if line.startswith("--- Aggregate Results"):
                in_agg = True
                continue
            if not in_agg:
                continue
            m = re.match(r"^([^:]+):\s*([-+0-9.eE]+)%\s*$", line.strip())
            if m:
                vals[m.group(1).strip()] = m.group(2)
        return vals

    def get(vals, *keys):
        for k in keys:
            if k in vals:
                return vals[k]
        return NA

    out = {}
    for name, section_lines in sections.items():
        vals = agg_vals(section_lines)
        if not vals:
            continue
        if "Attribution" in name:
            out["overhead_%"] = get(vals, "Mean overhead")
        elif "Overall host error WAPE" in name:
            out["overall_host_wape_grand_%"] = get(vals, "WAPE (grand total)")
            out["overall_host_wape_avg_%"] = get(vals, "WAPE (average per-experiment)")
        elif "Overall host error" in name:
            out["overall_host_rel_err_%"] = get(vals, "Average signed relative_error")
            out["overall_host_mape_%"] = get(vals, "Average MAPE")
        elif "Overall error WAPE" in name:
            out["overall_wape_grand_%"] = get(vals, "WAPE (grand total)")
            out["overall_wape_avg_%"] = get(vals, "WAPE (average per-experiment)")
        elif "Overall error" in name:
            out["overall_rel_err_%"] = get(vals, "Average signed relative_error")
            out["overall_mape_%"] = get(vals, "Average MAPE")
        elif "General error WAPE" in name:
            out["general_wape_grand_%"] = get(vals, "WAPE (grand total)")
            out["general_wape_avg_%"] = get(vals, "WAPE (average per-experiment)")
        elif "General error" in name:
            out["general_rel_err_%"] = get(vals, "Average signed relative_error")
            out["general_mape_%"] = get(vals, "Average MAPE")
        elif "WAPE" in name:
            out["wape_grand_%"] = get(vals, "WAPE (grand total)")
            out["wape_avg_%"] = get(vals, "WAPE (average per-experiment)")
        elif "Relative error" in name:
            out["rel_err_%"] = get(vals, "Average signed relative_error")
            out["mape_%"] = get(vals, "Average MAPE")
    return out

# ── Driver ────────────────────────────────────────────────────────────────────

PARSERS = {
    "per-core-freq-error": (PER_CORE_COLUMNS, parse_per_core),
    "general": (GENERAL_COLUMNS, parse_general),
    "chaos": (CHAOS_COLUMNS, parse_chaos),
}


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--scenario", required=True, choices=sorted(PARSERS))
    ap.add_argument("--results-dir", required=True)
    args = ap.parse_args()

    columns, parser = PARSERS[args.scenario]
    res_dir = Path(args.results_dir)
    if not res_dir.is_dir():
        raise SystemExit(f"ERROR: results dir not found: {res_dir}")

    metrics_files = sorted(res_dir.glob("*/metrics"))
    if not metrics_files:
        print(f"WARNING: no <tag>/metrics found under {res_dir}; nothing to summarize.")
        return 0

    rows = []
    for mf in metrics_files:
        tag = mf.parent.name
        try:
            text = mf.read_text().splitlines()
        except OSError as e:
            print(f"WARNING: cannot read {mf}: {e}")
            continue
        vals = parser(text)
        row = {"tag": tag}
        for col in columns:
            row[col] = vals.get(col, NA)
        rows.append(row)

    header = ["tag"] + columns

    csv_path = res_dir / "summary.csv"
    with open(csv_path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=header)
        w.writeheader()
        for r in rows:
            w.writerow(r)

    md_path = res_dir / "summary.md"
    with open(md_path, "w") as f:
        f.write("| " + " | ".join(header) + " |\n")
        f.write("| " + " | ".join(["---"] * len(header)) + " |\n")
        for r in rows:
            f.write("| " + " | ".join(str(r[h]) for h in header) + " |\n")

    widths = [len(h) for h in header]
    for r in rows:
        for i, h in enumerate(header):
            widths[i] = max(widths[i], len(str(r[h])))
    print("=== Summary across versions ===")
    print("  ".join(h.ljust(widths[i]) for i, h in enumerate(header)))
    print("  ".join("-" * widths[i] for i in range(len(header))))
    for r in rows:
        print("  ".join(str(r[h]).ljust(widths[i]) for i, h in enumerate(header)))
    print(f"\n  → Summary saved to {csv_path} and {md_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())