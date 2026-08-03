# Attribution Accuracy (stable-mean-diff-freq.sh)

`stable-mean-diff-freq.sh` tests whether SmartWatts attributes power changes to the right
process when the *other* cores change their power consumption.

## Test Scenario

### Rationale

The core attribution question: when the power of non-workload cores changes
dramatically, does the stressor's attributed consumption stay stable (it is
the only active process), while the host-level reference follows the core
frequency changes? A model that leaks other cores' power into the workload
process will show a flat — or wrongly varying — consumer trace.

The experiment forces a controlled, repeatable power delta on the
non-workload cores by switching the whole system between the hardware
minimum and maximum frequencies while the workload core stays pinned at
minimum.

### Experiment Flow

C-states are disabled on **all** online cores for the whole run (via
`cpupower idle-set -D 0`), and all cores are set to `userspace` governor so
frequency is fully script-controlled. IRQs are pinned to `IRQ_CPU` during the
measurement and released afterwards. The stressor runs through all three
phases:

```
|<-- PRE_STRESS -->|<-- LOW1 -->|<-- HIGH -->|<-- LOW2 -->|
idle               all cores @  all cores @  all cores @
                   HW_FREQ_MIN  HW_FREQ_MAX  HW_FREQ_MIN
                                 (WL+ADJ stay @ min)
```

1. **Pre-stress idle** (`PRE_STRESS`s).
2. **LOW1** — all online cores at `HW_FREQ_MIN_MHZ` (`OBSERVATION`s).
3. **HIGH** — workload CPU and its SMT sibling (`ADJACENT_CPU`, auto-detected
   from `thread_siblings_list`) stay at `HW_FREQ_MIN_MHZ`; every other core
   goes to `HW_FREQ_MAX_MHZ` (`OBSERVATION`s).
4. **LOW2** — all cores back to `HW_FREQ_MIN_MHZ` (`OBSERVATION`s), IRQs
   unpinned, stressor exits.

Timestamps written to `./data/timestamps.csv`:
`start, low1, high, low2, end`.

### Key Environment Variables

| Variable | Role |
|---|---|
| `SYSTEM` | Hardware identifier (`amd`/`intel`) selecting the compose file |
| `WORKLOAD_CPU` | Stressor CPU (must not equal `IRQ_CPU`) |
| `IDLE_CPUS` | Idle CPU list (used for consistency checks) |
| `IRQ_CPU` | IRQ sink during measurement |
| `PRE_STRESS` / `OBSERVATION` | Idle and per-phase durations (s) |

`ADJACENT_CPU` is auto-detected from `thread_siblings_list`; the
`HW_FREQ_MIN_MHZ`/`HW_FREQ_MAX_MHZ` range comes from `_read_hw_freq` in
`../common.sh`.

## Plumbing

### Usage

```bash
./smartwatts/validation/stable-mean-diff-freq.sh 30     # 30 experiments
./smartwatts/validation/stable-mean-diff-freq.sh plot   # regenerate plots + metrics
```

### Data Layout

```
validation/stable-mean-diff-freq/data/{SYSTEM}/{tag}/   full dataset (timestamps, extracted/, log)
validation/stable-mean-diff-freq/results/{SYSTEM}/{tag}/   curated plots + metrics
├── consumption_host.png
├── consumption_consumer.png
├── consumption_rapl.png
└── metrics
```

### Extraction and Metrics

The same `extract.sh` pipeline is used (host/rapl/consumer extractions
windowed by the phase timestamps). `_report_metrics` writes per-experiment
record counts and mean consumer/host power into `results/.../metrics`, so the
stability of the consumer mean across the LOW1 → HIGH → LOW2 transition is
directly checkable in the numbers, not just in the plot.
