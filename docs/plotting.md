# Plotting Pipeline

## Data Directory Convention

All experiment types (formula, DVFS, SMT) produce extracted data in a shared
directory layout. Each line of `timestamps.csv` defines one experiment; numbered
JSON files in the subdirectories correspond one-to-one with those rows.

```
{experiment}/data/{SYSTEM}/{tag}[/{mode}]/
├── timestamps.csv              Experiment phase timestamps (header + one row per run)
├── energy.json                 Raw scaphandre output (all timestamps, unfiltered)
├── socket/{N}.json             Per-experiment socket-level power data
├── host/{N}.json               Per-experiment host-level power data
├── consumer/{N}.json           Per-experiment stress-ng consumer records
├── overhead/{N}.json           Per-experiment scaphandre overhead
├── cores/{id}/{N}.json         Per-experiment per-core data (one subdirectory per CPU)
├── cores_sum/{N}.json          Sum-of-cores validation data (optional)
├── expected/{N}.json           Expected prediction data (optional, requires --expected flag)
├── consumers/{N}.json          PID-matched per-experiment records (experiment-type-specific)
└── old/                        Archived files from previous extractions
```

The `{mode}` component is present only for DVFS (`validation` or `energy-diff`).

---

## Common Plots

Every experiment type generates the following plots from the standard
subdirectories. Naming convention: `{metric}_{subdirectory}.png`.

| Plot | Source directory | Metrics | Description |
|---|---|---|---|
| `consumption_socket.png` | `socket/` | `consumption, activation, idle, background` | Socket-level power trace with active/idle/background breakdown |
| `consumption_host.png` | `host/` | `consumption, activation, idle, background` | Host-level power trace (includes DRAM, GPU, etc.) |
| `consumption_core_domain.png` | `socket/` | `core_domain_consumption, core_domain_background` | Socket's core domain substate (the subset of socket power attributed to CPU cores) |
| `consumption_consumer.png` | `consumer/` | `consumption` | Aggregate stress-ng process consumption over time |
| `consumption_overhead.png` | `overhead/` | `consumption` | Scaphandre's own consumption vs host total |
| `consumption_cores_sum.png` | `cores_sum/` | `cores_sum, reference` | Sum of individual core RAPL readings compared against the reference socket value (validation check) |
| `consumption_{id}.png` | `cores/{id}/` | `consumption` | Per-core raw power consumption over time — one per CPU directory |

### Per-Core Derived Metrics

For each core directory (`cores/{id}/`), the following additional plots are
generated. These are automatically created by `plot.sh` when it detects
individual core subdirectories.

| Plot | Metrics | Description |
|---|---|---|
| `proportion.png` | `proportion` | Estimated power share fraction assigned to this core by the model |
| `coefficient.png` | `coefficient` | RAPL coefficient value — the scaling factor used to convert utilization to power |
| `coef_diff_vs_power_change.png` | `coefficient_diff, power_change_microwatts` | Change in the coefficient against the measured change in power — validates whether coefficient adjustments track real power deltas |
| `proportion_ratio.png` | `proportion_ratio` | Ratio of coefficient-derived estimate to power-change-derived estimate (values near 1 indicate consistency) |
| `avg_proportion_ratio.png` | `avg_proportion_ratio` | Time-averaged proportion ratio across all cores, generated from the `cores/agg/` directory when available |

---

## Experiment-Specific Plots

| Experiment type | Plot | Source | Description |
|---|---|---|---|
| **DVFS** | `consumption_high_low.png` | `consumers/` via `plot.py` — metrics `high_frequency_consumption, low_frequency_consumption` | Direct comparison of the high-frequency and low-frequency stressor consumption over time |
| **DVFS** | `experiment_results.png` | `dvfs_plot.py energy-diff` | Bar chart comparing total energy (power × time) at max frequency vs half frequency; generated only in energy-diff mode |
| **SMT** | `experiment_results.png` | `consumers/` via `plot.py` — metrics `sum_adjacent, sum_separate, workload_consumption, adjacent_consumption, separate_1_consumption, separate_2_consumption` | Traces `sum_adjacent` and `sum_separate` plus all four individual consumption values over time — the gap between the two sums is the SMT-sharing validation signal |

Details for each experiment type's plots are in `docs/dvfs.md` and `docs/smt.md`.

---

## Plot Utilities

### `scripts/plot.py`

The core plotting engine. It reads per-experiment JSON arrays from a given
subdirectory, aligns them on a common time axis, and produces a time-series
plot. Two modes of operation:

- **Aggregated mode** (default): Buckets data points by rounded elapsed time,
  computes a summary statistic (mean, median, min, or max) and percentile bands
  (5th, 25th, 75th, 95th). Plots the aggregation line with shaded IQR
  (25th–75th) and full range (5th–95th) bands.
- **Individual mode** (`--no-aggregate`): Overlays each experiment as a separate
  line. Colors can be assigned by metric (default — each metric gets one color,
  single legend entry) or by experiment (`--no-color-by-metric` — each experiment
  gets its own color, each experiment-metric combo appears in the legend).

Vertical dashed lines from `timestamps.csv` column headers can be overlaid to
mark experiment phase transitions. These can optionally be excluded from the
legend (`--no-vertical-legend`).

### `scripts/dvfs_plot.py`

Specialized plotter for the DVFS energy-diff bar chart. Reads the per-phase
energy data and produces a side-by-side comparison of the two frequency
regimes. Only invoked by the DVFS experiment pipeline.

### `plot.sh`

Convenience wrapper that auto-detects available subdirectories in a data
directory and invokes `plot.py` for each with the appropriate metrics and
output path. Supports:

- **`--type dvfs|smt`** — enables experiment-specific consumers plots
  (consumption_high_low.png for DVFS, experiment_results.png for SMT)
- **Arbitrary extra arguments** — passed through to every `plot.py` invocation

Usage:
```
./plot.sh <data-dir> [--type dvfs|smt] [extra plot.py args...]
```

The script iterates over `socket/`, `host/`, `consumer/`, `overhead/`,
`cores/{id}/`, `cores_sum/`, `expected/`, and (when applicable) `consumers/`,
skipping any that do not exist. For per-core directories it additionally
generates the five derived-metric plots and handles the optional `cores/agg/`
directory.
