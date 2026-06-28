# Contention Resilience Experiments

## Test Scenario

### Rationale

When multiple physical cores run at low frequency due to low activity, a single
core starting a heavy workload causes its frequency to rise, driving the
package-wide power consumption significantly up. The other cores should keep a
constant power consumption profile — the workload did not concern them, and the
workloads executing on them should not be disrupted.

The introduced worker is pinned to an unrelated core, while another process runs
on a separate core. A model that is resilient to contention keeps the disruption
of co-runners to a minimum. A CPU-time-based method fails: it sees all processes
that ran for the same duration as having done the same work, so it attributes
the heavy worker's power surge to the co-runner, then suddenly removes that
power when the heavy worker finishes.

C-state transitions introduce a related failure mode: a co-runner may appear to
gain power when another core enters an idle state, even though its own workload
did not change. A C-state-aware model keeps this disruption to a minimum.

### Experiment Flow

The experiment uses two stress-ng processes on two physically distinct cores.
The workload stressor runs continuously at minimum frequency, while the target
stressor bursts at full frequency to create a power surge, then stops and
enters idle.

Four observation windows, each `SETTLE` seconds long, capture the transitions:

```
All CPUs C-state disabled, ondemand governor
All cores capped to min freq (except target + its SMT sibling)
│
├── [start] Workload stressor running alone at min freq
│
├── [start_target] Target CPU: full frequency range, idle disabled
│   Target stressor starts → both run concurrently (contention)
│
├── [stopped_target] Target stressor killed, C-states enabled for target
│   Workload continues alone while target enters idle
│
├── [stopped_workload] Workload stressor killed → all idle
│
└── [end]
```

Timestamps: `start, start_target, stopped_target, stopped_workload, end`

### Key Environment Variables

| Variable | Role |
|---|---|
| `CONTENTION_WORKLOAD_CPU` | Core running the steady background stressor |
| `CONTENTION_TARGET_CPU` | Core running the bursty stressor (must be on a different physical core) |
| `CONTENTION_TARGET_ADJACENT` | SMT sibling of `CONTENTION_TARGET_CPU` (auto-detected from `thread_siblings_list`); left uncapped alongside the target |
| `SETTLE` | Duration of each phase (seconds) |

---

## Plumbing

### Data Directory Structure

```
contention/data/{SYSTEM}/{tag}/
├── timestamps.csv                Experiment phase timestamps
├── energy.json                   Raw scaphandre output
├── log                           Scaphandre stderr
├── socket/{N}.json               Per-experiment socket-level data
├── host/{N}.json                 Per-experiment host-level data
├── consumer/{N}.json             Per-experiment stress-ng consumer records
├── overhead/{N}.json             Per-experiment scaphandre overhead
├── cores/{id}/{N}.json           Per-experiment per-core data
├── cores_sum/{N}.json            Sum-of-cores validation
├── consumers/{N}.json            PID-matched contention records
├── workload_pids.txt
├── target_pids.txt
└── old/                          Archived previous runs
```

See `docs/plotting.md` for the common plots (socket, host, consumer, overhead,
cores, cores_sum).

### Experiment-Specific Plots

| Plot | Source | Description |
|---|---|---|
| `experiment_results.png` | `consumers/` via `plot.py` — metrics `workload_consumption, target_consumption` | Traces both consumption values over time. A contention-resilient model shows stable workload consumption across all phases; a CPU-time-based method shows a spike during the contention window that disappears after the target stressor stops. |

### Metric Reports

`_report_metrics` calls `report_error.py` three times to compare adjacent
phases via the `--split-column`, `--before-column`, and `--after-column` flags:

1. **start → start_target** (`--split-column start_target --before-column start --after-column stopped_target`): compares the workload-alone baseline against the contention window.
2. **start_target → stopped_target** (`--split-column stopped_target --before-column start_target --after-column stopped_workload`): compares contention against post-target-stop recovery (C-state effect).
3. **stopped_target → stopped_workload** (`--split-column stopped_workload --before-column stopped_target --after-column end`): compares C-state recovery against full idle.

### Consumer Extraction

Per-experiment post-processing that reads `consumer/{N}.json` (from
`extract.sh`), groups records by timestamp, matches PIDs against the two PID
files (`workload_pids.txt`, `target_pids.txt`), and produces
`consumers/{N}.json` with per-timestamp fields: `workload_consumption` and
`target_consumption`.

### Hardware Context

Tested on an **Intel I3 system** with a **single voltage rail** — per-core
frequency settings reported by `cpupower` are silently ignored by the hardware.
The test relies on the `ondemand` governor to raise the target core's frequency
under load. On systems with per-core voltage domains, the power surge is
expected to be even more pronounced and localized.
