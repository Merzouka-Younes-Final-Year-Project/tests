# Overhead Measurement Experiments

## Test Scenario

### Rationale

Scaphandre's own power consumption adds to the host total. The overhead test
measures this by comparing total package power (via RAPL) before and after
starting scaphandre, using an independent RAPL recorder as ground truth.

System noise is reduced by freezing non-essential cgroups in addition to the
standard noise-reduction steps (stopping services, disabling ASLR, pinning IRQs,
etc.).

### Experiment Flow

A RAPL recorder polls `/sys/class/powercap/intel-rapl:0/energy_uj` at 2s
intervals for the entire duration. Scaphandre runs only during the "after"
phase:

```
All CPUs capped to min frequency
Non-essential cgroups frozen
RAPL recorder started
│
├── [start] Baseline settle (PRE_SCAPHANDRE s)  ← RAPL recording, no scaphandre
│
├── [enable] Scaphandre starts, settle (POST_SCAPHANDRE s)  ← RAPL + scaphandre
│
└── [end]
RAPL recorder stopped (SIGTERM → flushes JSON)
```

Timestamps: `start, enable, end`

No warmup phase is needed since the system is already at thermal equilibrium
from the noise-reduction setup. No stressors are used — the measurement is
purely about the system's idle power stability with and without the tool.

### Key Environment Variables

| Variable | Role |
|---|---|
| `PRE_SCAPHANDRE` | Settle time before starting scaphandre (default: 120) |
| `POST_SCAPHANDRE` | Settle time after starting scaphandre (default: 120) |
| `ESSENTIAL_CGROUPS` | Space-separated list of cgroup names to exclude from freezing (default: `init.scope system.slice user.slice`) |

---

## Plumbing

### Data Directory Structure

```
overhead/data/{SYSTEM}/{tag}/
├── timestamps.csv              Experiment phase timestamps
├── rapl_raw.json               Raw RAPL output (all timestamps, unfiltered)
├── rapl/{N}.json               Per-experiment windowed RAPL data
└── consumption_rapl.png        Package power plot with before/after markers
```

See `docs/plotting.md` for the plotting pipeline.

### Metric Reports

`_report_metrics` runs `report_overhead.py` on the `rapl/` data to compare
package power before and after scaphandre starts:

- **Field**: `power_w` (watts, computed from delta energy / delta time).
- **Metrics**: `diff` (after_mean - before_mean in watts).
- **Split**: at `enable` column, with `start` as before-column and `end` as
  after-column.

### Cgroup Freezing

This technique is inspired by the **METRION** research paper's approach to
minimising OS noise during power measurement experiments. Non-essential
cgroups are frozen to prevent background activity (daemon wakeups, periodic
timers, desktop processes) from perturbing the power readings.

The script iterates all child cgroups under `/sys/fs/cgroup/`, writing `1` to
`cgroup.freeze` for every cgroup not in the essential list. After the
experiment, it writes `0` to thaw all cgroups.

Essential cgroups (default): `init.scope`, `system.slice`, `user.slice`.
Because these include `user.slice` (the terminal), the script's own logging
output is not interrupted.

### RAPL Recorder

`scripts/record_rapl.py` is a standalone Python script that:

- Opens `/sys/class/powercap/intel-rapl:0/energy_uj` every 2 seconds.
- Computes instantaneous power (watts) from the microjoule delta.
- Handles the microjoule counter wraparound via `max_energy_range_uj`.
- On SIGTERM/SIGINT, flushes all accumulated records as a JSON array to the
  output file and exits cleanly.

Usage:

```
python scripts/record_rapl.py <output_path>
```

The script requires no external dependencies — only the Python standard library.

### Inline Extraction

Instead of calling the shared `extract.sh`, overhead.sh performs its own
lightweight extraction: for each experiment in `timestamps.csv`, it windows
`rapl_raw.json` by `[start, next_start)` into `rapl/{N}.json` using `jq`.

### Plotting

A single plot is generated per tag:

- **`consumption_rapl.png`** — aggregated time-series of package power (watts)
  across all experiments, with vertical lines at the average `start` and
  `enable` timestamps to show the before/after split.

### Hardware Context

The primary metric is total package power from the RAPL interface
(`intel-rapl:0`). This is socket-level power including all domains (cores,
uncore, etc.).
