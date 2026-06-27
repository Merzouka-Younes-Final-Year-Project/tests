# SMT validation script

## Approach

Single concurrent phase: all three stressors (SMT_WORKLOAD_CPU, ADJACENT_CPU, SMT_SEPARATE_CPU) run
simultaneously at the same frequency for `SETTLE` seconds. PID-tracked consumer extraction
produces per-timestamp flat records with `workload_consumption`, `adjacent_consumption`,
`separate_consumption`, and computed `swa` (workload + adjacent) and `sws` (workload + separate).

The `experiment_results.png` plot shows `swa` vs `sws` over time — since all three processes ran
for the same duration, an SMT-aware power attribution should show `swa < sws`.

## smt.sh — structure

| Component | Description |
|---|---|
| `SETTLE` (default 60) | Concurrent stress duration (seconds) |
| `SMT_PRE_STRESS` (default 30) | Idle before stress |
| `SMT_POST_STRESS` (default 30) | Idle after stress |
| `_load_env()` | Source .env, validate, default SMT_WORKLOAD_CPU (→WORKLOAD_CPU) / SMT_SEPARATE_CPU (→TARGET_CPU), auto-detect ADJACENT_CPU, validate SMT_SEPARATE_CPU != ADJACENT_CPU |
| `_ensure_binaries()` | Compiles TAGS via cargo |
| `_run_experiment()` | Single concurrent phase (see below) |
| `_run_tag_plots()` | Standard plots + `plot.py` on consumers/ with `--metrics swa,sws` |
| `_curate_graphs()` | Standard curation + `experiment_results.png` |

Timestamps CSV header: `start,stressor_start,stressor_stop,end`

### Experiment timeline

```
start ─── PRE_STRESS idle ─── stressor_start ─── SETTLE ─── stressor_stop ─── POST_STRESS idle ─── end
                                  │
         ┌────────────────────────┼────────────────────────┐
     stress-ng                 stress-ng                 stress-ng
     SMT_WORKLOAD_CPU          ADJACENT_CPU              SMT_SEPARATE_CPU
       PID →                  PID →                     PID →
    workload_pids.txt       adjacent_pids.txt        separate_pids.txt
```

**C-states**: disabled on all three stressed cores during stress; enabled before and after.
**Frequency**: locked to `FREQUENCY` by `_reduce_noise` — single fixed frequency throughout.
**Stressor**: `stress-ng -c 1` pinned via `taskset`, one per core, all started together.

### PID tracking

Three per-tag files, cleared at the start of each tag, appended per experiment:

| File | Contains PIDs of |
|---|---|
| `workload_pids.txt` | stress-ng on SMT_WORKLOAD_CPU |
| `adjacent_pids.txt` | stress-ng on ADJACENT_CPU |
| `separate_pids.txt` | stress-ng on SMT_SEPARATE_CPU |

PID capture uses CPU-based matching (`_record_stressor_pid tag cpu`): finds the
`/usr/bin/stress-ng` parent by `--taskset $cpu` in cmdline, then its `stress-ng-cpu`
child via `pgrep -P`. This works across Docker containers (parent and child share
the same PID namespace inside the container). Falls back to `head -1` when no CPU
is specified.

## Consumer extraction (`scripts/extract_smt_consumers.py`)

Reuses `extract.sh`'s `consumer/{N}.json` output (which contains ALL stress-ng consumer records).
For each experiment file:

1. Group records by timestamp
2. For each timestamp group, match PIDs against the three PID lists
3. Emit one flat record:

```json
{
  "timestamp": <timestamp>,
  "workload_consumption": <µW> | null,
  "adjacent_consumption": <µW> | null,
  "separate_consumption": <µW> | null,
  "workload_core_times_proportions": <[...]> | null,
  "adjacent_core_times_proportions": <[...]> | null,
  "separate_core_times_proportions": <[...]> | null,
  "swa": workload + adjacent | null,
  "sws": workload + separate | null
}
```

4. Write to `consumers/{N}.json`

SWA and SWS are `null` when either constituent value is missing.

## Plotting

- **Standard plots** (socket, host, consumer, overhead, cores) — generated as before
- **SWA/SWS plot** — `scripts/plot.py --metrics swa,sws` on the `consumers/` directory → `experiment_results.png`

The old `scripts/smt_compare.py` is no longer called (fully replaced by the consumer extraction + `plot.py`). The `experiment_results.png` name is preserved for curation compatibility.

## Environment variables

| Variable | Default | Description |
|---|---|---|
| `SMT_WORKLOAD_CPU` | `$WORKLOAD_CPU` | CPU for the workload stressor |
| `SMT_SEPARATE_CPU` | `$TARGET_CPU` | Separate physical core (must differ from ADJACENT_CPU) |
| `SETTLE` | 60 | Concurrent stress duration (seconds) |
| `SMT_PRE_STRESS` | 30 | Idle before stress (seconds) |
| `SMT_POST_STRESS` | 30 | Idle after stress (seconds) |

`ADJACENT_CPU` is auto-detected from `SMT_WORKLOAD_CPU`'s `thread_siblings_list`.
Frequency is locked to `FREQUENCY` by `_reduce_noise` on `WORKLOAD_CPU` (infrastructure, not stressor placement).
