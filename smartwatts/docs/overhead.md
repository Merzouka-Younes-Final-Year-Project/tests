# Overhead Measurement (overhead.sh)

`overhead.sh` measures SmartWatts' own power consumption by comparing total
package power before and after the stack starts.

## Test Scenario

### Rationale

SmartWatts (formula + sensor containers, MongoDB, sampling) consumes power
itself, adding to the host total. This experiment quantifies that overhead by
recording the socket RAPL power with the stack off and with the stack on,
under minimal-noise conditions, using an independent RAPL recorder as ground
truth.

System noise is reduced by freezing non-essential cgroups in addition to the
standard noise-reduction steps from `../common.sh` (stopping services,
disabling ASLR, pinning IRQs, etc.).

### Experiment Flow

No stressors are used — the measurement is purely about idle power stability
with and without the tool. The independent RAPL recorder (`record_rapl.py`)
polls `intel-rapl:0` every 2 seconds for the entire run:

```
All CPUs capped to min frequency
Non-essential cgroups frozen
RAPL recorder started
│
├── [start] Baseline settle (PRE_SCAPHANDRE s)   ← RAPL recording, stack off
│
├── [enable] Stack starts, settle (POST_SCAPHANDRE s)  ← RAPL + SmartWatts
│
└── [end]   Stack stopped, recorder stopped (SIGTERM → flushes JSON)
```

Timestamps written to `./data/timestamps.csv`: `start, enable, end`.

### Key Environment Variables

| Variable | Role |
|---|---|
| `SYSTEM` | Hardware identifier selecting the compose file |
| `PRE_SCAPHANDRE` | Settle time before starting the stack (default: 120 s) |
| `POST_SCAPHANDRE` | Settle time after starting the stack (default: 120 s) |
| `ESSENTIAL_CGROUPS` | Cgroups excluded from freezing (default: `init.scope system.slice user.slice`) |

## Plumbing

### Cgroup Freezing

Inspired by the METRION paper's approach to minimising OS noise: the script
writes `1` to `cgroup.freeze` for every cgroup under `/sys/fs/cgroup/` not in
`ESSENTIAL_CGROUPS`, and `0` to thaw after the run. The essential list keeps
the script's own terminal (`user.slice`) and system services alive.

### RAPL Recorder

`scripts/record_rapl.py` (shared with the Scaphandre overhead test) opens
`/sys/class/powercap/intel-rapl:0/energy_uj` every 2 seconds, computes
instantaneous watts from the microjoule delta (handling counter wraparound
via `max_energy_range_uj`), and on SIGTERM/SIGINT flushes all records as a
JSON array to the output path.

### Inline Extraction

Instead of the shared `extract.sh`, overhead.sh windows the raw recorder JSON
itself: for each experiment, `rapl_raw.json` is sliced to `[start, next_start)`
into `./data/rapl/{N}.json` with `jq`. SmartWatts CSV extraction is also
attempted as a reference, but the metrics are computed from the independent
recorder.

### Usage

```bash
./smartwatts/overhead.sh 10     # 10 experiments
./smartwatts/overhead.sh plot   # regenerate plots + metrics
```

### Data Layout

```
overhead/data/{SYSTEM}/{tag}/
├── timestamps.csv              experiment phase timestamps
├── rapl_raw.json               raw recorder output (unfiltered)
├── rapl/{N}.json               per-experiment windowed RAPL data
└── consumption_rapl.png        package power with before/after markers
overhead/results/{SYSTEM}/{tag}/
├── consumption_rapl.png
└── metrics
```

### Metrics

`report_overhead.py` compares package power before and after the `enable`
split (before-column `start`, after-column `end`, field `power_w`),
producing `diff` (after mean − before mean, watts) and `relative` metrics
saved to `results/.../metrics`.
