# Core C-state Experiment (test.sh)

`test.sh` is the SmartWatts counterpart of the Scaphandre `test.sh`: it runs
back-to-back experiments with stress-ng on the workload core while toggling
C-states on the idle cores, and validates that the model's power readings
react to both the stressor and the idle-core power change.

## Test Scenario

### Rationale

If per-process attribution works, the stressor's attributed consumption
should rise when it starts, stay roughly stable while it runs, and the
socket-level RAPL reference should drop when C-states are disabled on idle
cores (the disabled cores no longer enter deep sleep). The experiment makes
both effects visible in one run and provides timestamps to align the plots.

### Experiment Flow

```
|<-- PRE_STRESS -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- PRE_STRESS -->|
idle               stressor starts     C-states OFF        C-states ON         stressor killed  idle
```

Per experiment:

1. **Pre-stress idle** (`PRE_STRESS`s) — baseline, nothing running.
2. **Stressor** — stress-ng (prime method) started on `WORKLOAD_CPU`,
   `OBSERVATION`s of untouched C-states.
3. **C-states OFF** — `cpupower idle-set -D 0` on every `IDLE_CPUS`,
   `OBSERVATION`s.
4. **C-states ON** — `cpupower idle-set --enable-all`, `OBSERVATION`s.
5. **Post-stress idle** (`PRE_STRESS`s) — stressor killed, return to idle.

Timestamps written to `./data/timestamps.csv`:
`start, stressor, disabled, enabled, stopped, post_stop`.

### Key Environment Variables

| Variable | Role |
|---|---|
| `WORKLOAD_CPU` | Logical CPU for the stressor (must not equal `IRQ_CPU`) |
| `IDLE_CPUS` | Comma-separated logical CPUs whose C-states are toggled |
| `IRQ_CPU` | Single logical CPU receiving all pinned IRQs |
| `FREQUENCY` | Locked frequency for the workload core (MHz) |
| `PRE_STRESS` | Idle observation before/after stress (s) |
| `OBSERVATION` | Duration of each in-stress window (s); `STRESS_DURATION = OBSERVATION × 3` |

The script refuses to run if `IRQ_CPU` and `WORKLOAD_CPU` are the same core.

## Plumbing

### Pipeline

```
test.sh
├── _reduce_noise / _restore_noise        via ../common.sh
├── cleanup.sh                            wipe previous smartwatts/data
├── docker compose up (docker-compose-$SYSTEM.yaml)  20s settle
├── N × _run_experiment                   timestamps.csv
├── docker compose down
└── extract.sh → extracted/{host,rapl,consumer}/{N}.json
```

### Usage

```bash
./smartwatts/test.sh 30     # 30 experiments
./smartwatts/test.sh plot   # regenerate plots from existing data (in ./extracted)
```

### Data Layout

```
smartwatts/data/                    raw CSV PowerReports from the stack
./data/timestamps.csv               per-experiment phase timestamps
./extracted/host/{N}.json           RAPL package power (consumption)
./extracted/rapl/{N}.json           RAPL package power (power_w)
./extracted/consumer/{N}.json       stressor cgroup power (consumption)
./extracted/consumption_{host,consumer}.png
```

Note that `test.sh` writes into the **current working directory** — run it
from the repo root (as `formula.sh` does) or from `smartwatts/` itself.

### Plots

`plot.py` runs on the `host` and `consumer` extractions with metric
`consumption`; the resulting traces are aligned against the phase timestamps,
making the C-state OFF/ON power step visible in the host plot.
