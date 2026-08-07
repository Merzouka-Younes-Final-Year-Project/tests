# Attribution Accuracy (per-core-freq-error.sh)

`per-core-freq-error.sh` measures the per-core frequency error of SmartWatts'
CPU power models: it estimates the power attribution error (W) and relative
error (%) for the workload when the *other* cores run at a different
frequency than the workload core.

## Test Scenario

### Rationale

The core attribution question: when the power of non-workload cores changes
dramatically, does the stressor's attributed consumption stay stable (it is
the only active process), while the host-level reference follows the core
frequency changes? A model that leaks other cores' power into the workload
process will show a flat — or wrongly varying — consumer trace.

The experiment forces a controlled, repeatable power delta on the
non-workload cores by switching them between the hardware minimum and maximum
frequencies while the workload core stays pinned at minimum.

### Experiment Flow

C-states are disabled on **all** online cores for the whole run (via
`cpupower idle-set -D 0`), and all cores are set to `userspace` governor so
frequency is fully script-controlled. IRQs are pinned to `IRQ_CPU` during the
measurement and released afterwards. The stressor runs on `WORKLOAD_CPU`
through both phases:

```
|<-- PRE_WAIT -->|<-- PHASE1 -->|<-- PHASE2 -->|<-- POST_WAIT -->|
idle             all cores @    WL core @ MIN, all cores @ MIN
                 FREQ_MIN       every other @ FREQ_MAX
```

1. **Pre-wait idle** (`PRE_WAIT`s).
2. **PHASE1** — all online cores at `FREQ_MIN_MHZ` (`SETTLE`s).
3. **PHASE2** — workload CPU stays at `FREQ_MIN_MHZ`; every other core goes to
   `FREQ_MAX_MHZ` (`SETTLE`s).
4. **Post-wait** (`POST_WAIT`s), IRQs unpinned, stressor exits.

The stressor is started **before** phase 1 and never killed: it is launched
with a wall-clock timeout (`SETTLE`×2 plus a margin) and the script always
waits for it. Only the consumer samples that fall inside the two phase
windows are attributed to the workload (each phase records the stressor's
cgroup scope and matches the corresponding PowerReports).

Timestamps written to `data/timestamps.csv`: `start, low1, high, low2, end`.

### Key Environment Variables

| Variable | Role |
|---|---|
| `SYSTEM` | Hardware identifier (`amd`/`intel`) selecting the compose file |
| `WORKLOAD_CPU` | Stressor CPU (must not equal `IRQ_CPU`) |
| `IDLE_CPUS` | Idle CPU list (used for consistency checks) |
| `IRQ_CPU` | IRQ sink during measurement |
| `SETTLE` | Per-phase duration (s) |
| `PRE_WAIT` / `POST_WAIT` | Idle before/after the two phases (s) |

`FREQ_MIN_MHZ`/`FREQ_MAX_MHZ` come from `_read_available_freqs` in
`../common.sh` (the `userspace`-usable steps reported by
`cpupower frequency-info`), so the pinned range matches what the kernel
actually accepts.

## Plumbing

### Usage

```bash
./smartwatts/validation/per-core-freq-error.sh 30     # 30 experiments
./smartwatts/validation/per-core-freq-error.sh plot   # regenerate plots + metrics
```

Offline reprocessing of a previously captured raw dataset:

```bash
# replay the raw hwpc CSVs through the formula and compute the metrics
./smartwatts/validation/per-core-freq-error.sh infer --input <raw-sensor-csv-dir> \
    --output <formula-output-dir>
./smartwatts/validation/per-core-freq-error.sh result --output-dir <formula-output-dir>
```

### Data Layout

```
validation/per-core-freq-error/experiment/data/{SYSTEM}/   full dataset (timestamps, extracted/, log)
validation/per-core-freq-error/experiment/results/{SYSTEM}/   curated plots + metrics
├── consumption_host.png
├── consumption_consumer.png
├── consumption_rapl.png
└── metrics
```

### Extraction and Metrics

The same `extract.sh` pipeline is used (host/rapl/consumer extractions
windowed by the phase timestamps). `_report_metrics` (via `metrics.py`) reads
the per-phase stressor cgroup scopes from `phases.csv` and, for every
experiment row, reports the phase-1 mean (`m1`), phase-2 mean (`m2`), the
absolute difference (`diff`, W) and the relative error (`rel_err`, % =
`diff / m1`), plus robust aggregates across all experiments.
