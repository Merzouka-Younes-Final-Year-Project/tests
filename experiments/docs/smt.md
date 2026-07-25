# SMT Validation Experiments

## Test Scenario

### Rationale

An SMT-aware power attribution model should distinguish between two processes
running in parallel on the same physical core (using Hyper Threading) and two
processes running on physically distinct cores. Running two workloads on the
same physical core via HT saves energy at the cost of reduced computational
throughput due to µarch resource contention. An SMT-aware model registers the
lower combined power compared to the isolated execution setup, while a
CPU-time-based method sees all workloads running for the same duration and
splits the measured power equally among them.

The challenge mirrors the DVFS case: when two processes run concurrently versus
separately, the system reflects the difference in the RAPL measurement. The
test scenario aggregates the measurement across the parallel and separate
configurations into a single observation, leaving the attribution model to
disaggregate based on its internal understanding of resource sharing.

### Experiment Flow

The experiment uses four stress-ng processes on four distinct Linux CPUs: the
workload and its SMT sibling share one physical core (sharing execution
resources via HT), while two separate processes each run on their own
distinct physical core. All four run simultaneously at the same fixed
frequency for a single `SETTLE`-second phase.

```
Pre-stress idle (SMT_PRE_STRESS)
│
├── Four stressors start concurrently:
│   ├── SMT_WORKLOAD_CPU (workload)
│   ├── ADJACENT_CPU (same physical core, auto-detected from thread siblings)
│   ├── SMT_SEPARATE_CPU_1 (different physical core)
│   └── SMT_SEPARATE_CPU_2 (different physical core)
│
├── All run at fixed frequency for SETTLE seconds
│
└── Post-stress idle (SMT_POST_STRESS)
```

Timestamps: `start, stressor_start, stressor_stop, end`

After all experiments, `_extract_smt_consumers` matches PIDs against the four
PID files (`workload_pids.txt`, `adjacent_pids.txt`, `separate_1_pids.txt`,
`separate_2_pids.txt`) to produce per-timestamp records. Each record contains
the individual consumption values and two computed sums:

- `sum_adjacent` — workload + adjacent (same physical core)
- `sum_separate` — separate_1 + separate_2 (pooled independent cores)

The validation plot traces both sums over time. An SMT-aware attribution model
produces a positive gap where `sum_adjacent < sum_separate`,
reflecting the energy saved by HT resource sharing. A CPU-time-based model
produces overlapping traces (equal power split).

### Key Environment Variables

| Variable | Role |
|---|---|
| `SMT_WORKLOAD_CPU` | Core running the workload stressor |
| `ADJACENT_CPU` | SMT sibling of `SMT_WORKLOAD_CPU` (auto-detected from `thread_siblings_list`) |
| `SMT_SEPARATE_CPU_1` | First separate physical core (must differ from `ADJACENT_CPU`) |
| `SMT_SEPARATE_CPU_2` | Second separate physical core (must differ from the others) |
| `SETTLE` | Concurrent stress duration (seconds) |
| `SMT_PRE_STRESS` / `SMT_POST_STRESS` | Idle before / after stressors |

---

## Plumbing

### Data Directory Structure

```
smt/data/{SYSTEM}/{tag}/
├── timestamps.csv              Experiment phase timestamps
├── energy.json                 Raw scaphandre output
├── log                         Scaphandre stderr
├── socket/{N}.json             Per-experiment socket-level data
├── host/{N}.json               Per-experiment host-level data
├── consumer/{N}.json           Per-experiment stress-ng consumer records
├── overhead/{N}.json           Per-experiment scaphandre overhead
├── cores/{id}/{N}.json         Per-experiment per-core data
├── cores_sum/{N}.json          Sum-of-cores validation
├── consumers/{N}.json          PID-matched SMT records
├── workload_pids.txt
├── adjacent_pids.txt
├── separate_1_pids.txt
├── separate_2_pids.txt
└── old/                        Archived previous runs
```

See `docs/plotting.md` for the common plots (socket, host, consumer, overhead,
cores, cores_sum).

### Experiment-Specific Plots

| Plot | Source | Description |
|---|---|---|
| `experiment_results.png` | `consumers/` via `plot.py` — metrics `sum_adjacent, sum_separate, workload_consumption, adjacent_consumption, separate_1_consumption, separate_2_consumption` | Traces both sums plus all four individual consumption values over time. An SMT-aware model produces `sum_adjacent < sum_separate`; CPU-time attribution produces overlapping traces. |

### Consumer Extraction

Per-experiment post-processing that reads `consumer/{N}.json` (from `extract.sh`),
groups records by timestamp, matches PIDs against the four PID files
(`workload_pids.txt`, `adjacent_pids.txt`, `separate_1_pids.txt`,
`separate_2_pids.txt`), and produces `consumers/{N}.json` with per-timestamp
fields: `workload_consumption`, `adjacent_consumption`, `separate_1_consumption`,
`separate_2_consumption`, `sum_adjacent`, and `sum_separate`. The sum fields
are null when either constituent is missing.

### Hardware Context

Tested on an **AMD 8-CPU system** (4 physical cores). The workloads ran on
CPUs 1 (workload) and its SMT sibling 5 (adjacent, same physical core) as the
HT-sharing pair, while CPUs 2 and 3 (each on distinct physical cores) served
as `SMT_SEPARATE_CPU_1` and `SMT_SEPARATE_CPU_2`. CPUs 0 and 4 (another
physical core) were reserved for system/IRQ isolation and did not host test
workloads.
