# SMT Validation (smt.sh)

`smt.sh` validates that SmartWatts distinguishes SMT-shared execution (two
threads on one physical core) from separate-core execution.

## Test Scenario

### Rationale

Two processes sharing a physical core via hyper-threading contend for the
same execution units; their combined power is lower than two identical
processes on separate cores. If the model understands the underlying counters
correctly, the sum of the SMT pair's attributed power should be below the sum
of the two separate stressors. The experiment runs all four stressors
concurrently and compares the two sums.

### Experiment Flow

Four stress-ng processes run simultaneously for `SETTLE`s:

- **workload** on `SMT_WORKLOAD_CPU` and **adjacent** on `ADJACENT_CPU` (the
  SMT sibling, auto-detected from `thread_siblings_list`) — one physical core;
- **separate 1** and **separate 2** on two distinct physical cores
  (`SMT_SEPARATE_CPU_1`/`SMT_SEPARATE_CPU_2`).

All four core assignments must be pairwise distinct. C-states are disabled on
the four cores during stress and re-enabled afterwards.

```
|<-- SMT_PRE_STRESS -->|<-- SETTLE: 4 concurrent stressors -->|<-- SMT_POST_STRESS -->|
idle                   workload + adjacent + 2 separate       idle
```

Timestamps written to `./data/timestamps.csv`:
`start, stressor_start, stressor_stop, end`.

### Key Environment Variables

| Variable | Role |
|---|---|
| `SYSTEM` | Hardware identifier selecting the compose file |
| `SMT_WORKLOAD_CPU` | Stressor CPU (defaults to `WORKLOAD_CPU`) |
| `SMT_SEPARATE_CPU_1` | First separate core (defaults to `TARGET_CPU`) |
| `SMT_SEPARATE_CPU_2` | Second separate core |
| `SMT_PRE_STRESS` | Idle before stress (default: 30 s) |
| `SMT_POST_STRESS` | Idle after stress (default: 30 s) |
| `SETTLE` | Concurrent stress duration (default: 60 s) |

The duplicate-core check exits with an error rather than silently misrunning.

## Plumbing

### Cgroup-scope tracking

SmartWatts tracks processes by cgroup scope, not PID, so the script records
the scope name of each stressor's child process during the run
(`/proc/<pid>/cgroup`, basename of the third field) into
`./data/{workload,adjacent,separate_1,separate_2}_cgroup.txt`. This survives
container/docker scope renames that can occur between runs.

### Per-experiment consumer extraction

`_extract_smt_consumers` runs on top of the shared `extract.sh` output:

- For each experiment, resolves each recorded scope to its
  `stress.slice/stress-ng.slice/<scope>/PowerReport.csv`.
- Computes the mean power of each stressor within `[start, next_start)`
  (falling back to `null` if the scope cannot be resolved).
- Writes `./data/consumers/{N}.json` containing the four per-stressor means
  plus `sum_adjacent` (workload + adjacent) and `sum_separate` (separate 1 +
  separate 2).

### Usage

```bash
./smartwatts/smt.sh 30     # 30 experiments
./smartwatts/smt.sh plot   # regenerate plots
```

### Data Layout

```
smt/data/{SYSTEM}/{tag}/        full dataset (timestamps, pid/cgroup files, consumers/, extracted/)
smt/results/{SYSTEM}/{tag}/     curated plots
├── consumption_host.png
├── consumption_consumer.png
└── experiment_results.png      sum_adjacent vs sum_separate comparison
```

`experiment_results.png` plots the metrics
`sum_adjacent, sum_separate, workload_consumption, adjacent_consumption,
separate_1_consumption, separate_2_consumption`, making the SMT-pair vs
separate-core power difference directly visible.
