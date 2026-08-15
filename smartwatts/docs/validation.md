# Attribution Validation (general.sh)

`general.sh` quantifies SmartWatts' per-process attribution error by
comparing the attributed consumption of a single controlled workload against
the measured RAPL package power delta.

## Test Scenario

### Rationale

With a single controlled stressor, the true cost of that workload is the
package power delta: (power while stressed) − (idle baseline). The attributed
consumption from SmartWatts should match that delta. Deviation between the
two is the attribution error. The method is inspired by the METRION paper:
minimise OS noise by freezing non-essential cgroups and measuring against an
idle baseline.

A stable CPU policy is applied before measurement so the workload core can
scale freely (turbo allowed) while the rest of the system is quiet:

- All cores: `userspace`, pinned at `HW_FREQ_MIN_MHZ`, C-states enabled,
  turbo boost **enabled**.
- Workload core only: switched to `ondemand`, full frequency range
  (`HW_FREQ_MIN_MHZ`–`HW_FREQ_MAX_MHZ`), C-states enabled.
- `VALIDATION_POLICY_SETTLE` seconds of settling before the stack starts.

Device workqueues (SCSI TMF, writeback) are restricted to housekeeping CPUs
via `VALIDATION_MASK` to avoid kworker noise on the workload core.

### Experiment Flow

```
|<-- VALIDATION_PRE_STRESS -->|<-- VALIDATION_OBSERVATION -->|<-- VALIDATION_PRE_STRESS -->|
idle baseline                 stressor on VALIDATION_WORKLOAD_CPU       idle recovery
```

Timestamps written to `./data/timestamps.csv`:
`start, stress_start, stress_stop, end`.

### Key Environment Variables

| Variable | Role |
|---|---|
| `SYSTEM` | Hardware identifier selecting the compose file |
| `VALIDATION_WORKLOAD_CPU` | Stressor CPU (defaults to `WORKLOAD_CPU`) |
| `VALIDATION_OBSERVER_CPU` | Observer CPU (defaults to `TARGET_CPU`) |
| `VALIDATION_MASK` | CPU mask for device workqueues (default: `11`) |
| `VALIDATION_PRE_STRESS` | Idle before/after stress (default: 60 s) |
| `VALIDATION_OBSERVATION` | Stress observation window (default: 60 s) |
| `VALIDATION_POLICY_SETTLE` | Settle after applying the power policy (default: 10 s) |

`VALIDATION_WORKLOAD_ADJACENT` (the SMT sibling) is auto-detected and kept
online; the run metadata is snapshotted to `./data/run_metadata.env`
(governor, scaling range, boost state, C-state disable files, sibling list).

## Plumbing

### Consumer-to-power matching

`_extract_validation_consumers` matches the stressor's attributed records
against the host RAPL reference within each stress window:

1. Idle baseline: robust mean (IQR-based, from `scripts/stats_utils.py`) of
   the host RAPL consumption in `[start, stress_start)`.
2. Join consumer and host records by timestamp bucket inside
   `[stress_start, stress_stop)`.
3. For each bucket, output `consumer_consumption` (mean attributed) and
   `consumption` (host power − idle baseline, i.e. the workload-only delta).

Results land in `./data/validation/{N}.json`; previous runs are moved to
`validation/old/`. A non-positive workload reference mean triggers a warning
that MAPE is invalid for that run.

### Usage

```bash
./smartwatts/validation/general.sh 20     # 20 experiments
./smartwatts/validation/general.sh plot   # regenerate plots + metrics
./smartwatts/validation/general.sh extract  # re-run matching on saved data
```

### Data Layout

```
validation/general/data/{SYSTEM}/{tag}/
├── timestamps.csv
├── run_metadata.env
├── extracted/{host,rapl,consumer}/{N}.json
├── validation/{N}.json               matched consumer-vs-total records
├── consumption_{host,consumer,rapl,validation}.png
validation/general/results/{SYSTEM}/{tag}/
├── consumption_{host,consumer,rapl,validation}.png
└── metrics
```

### Metrics

`report_error.py` computes the **MAPE** (metric `mape`, default field
`consumer_consumption` vs reference `consumption`) and **WAPE** (metric
`wape`, reporting both the grand total and the average per experiment). MAPE
is the mean of `|reference − field| / reference` per experiment, averaged
across experiments; it is a non-negative aggregate, so per-record signs never
cancel. Both are concatenated into `results/.../metrics`.
