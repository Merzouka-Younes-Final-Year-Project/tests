# SMT validation script

## Approach

New script (`smt.sh`) that sources `common.sh` for all reusable plumbing, same pattern
as `dvfs.sh` and `formula.sh`. ADJACENT_CPU is auto-detected from the Linux sysfs
`thread_siblings_list` of WORKLOAD_CPU.

A new Python script (`scripts/smt_compare.py`) generates the SMT comparison overlay
plot by reading per-core JSON and the multi-start timestamps CSV.

## smt.sh — structure

| Component | Description |
|---|---|
| `SMT_PRE_STRESS`  (default 30) | Rest/idle between phases |
| `SMT_POST_STRESS` (default 30) | Idle after all phases |
| `SMT_SETTLE`      (default 30) | In-stress settling per phase |
| `_load_env()` | Source .env, validate, auto-detect ADJACENT_CPU, validate TARGET_CPU != ADJACENT_CPU |
| `_ensure_binaries()` | Same as dvfs.sh (prefix `_smt_`), compiles TAGS via cargo |
| `_run_experiment()` | 3-phase experiment (see below) |
| `_run_tag_plots()` | Standard plots + `smt_compare.py` overlay |
| `_curate_graphs()` | Standard curation + `experiment_results.png` |

Timestamps CSV header:
`start_1,stressor_1,stop_1,start_2,stressor_2,stop_2,start_3,stressor_3,stop_3,end`

### Experiment timeline

```
start_1 ─── PRE_STRESS idle ─── stressor_1 ─── SETTLE ─── stop_1
  │                                                │
  │                              (kill stress-ng, enable C-states)
  │                                                │
  └──────────── PRE_STRESS rest ─── start_2 ───────┘
                                        │
                                   stressor_2 ─── SETTLE ─── stop_2
                                        │                    │
                                        │   (kill both, C-states on)
                                        │                    │
                                        └─ PRE_STRESS rest ──┘
                                                              │
                                                         start_3
                                                            │
                                                       stressor_3 ─── SETTLE ─── stop_3
                                                            │                    │
                                                            │   (kill both, C-states on)
                                                            │                    │
                                                            └─ POST_STRESS idle ─┘
                                                                                  │
                                                                                 end
```

| Phase | Cores | Measurement | Label |
|---|---|---|---|
| 1 (solo) | WORKLOAD_CPU | Core consumption | Solo |
| 2 (SMT pair) | WORKLOAD_CPU + ADJACENT_CPU | Sum of both | SMT pair |
| 3 (separate) | WORKLOAD_CPU + TARGET_CPU | Sum of both | Separate cores |

**C-states**: disabled on actively stressed cores during each phase; enabled between phases and during rest.
**Frequency**: locked to `FREQUENCY` by `_reduce_noise` (common.sh) — no changes during the experiment.
**Stressor**: `stress-ng -c 1` pinned via `taskset`, one per stressed core.

## smt_compare.py — overlay plot

Placed in `scripts/`. Imports helper functions from `plot.py`.

### Data loading

For each experiment in `timestamps.csv`:
- **Solo**: `cores/${WORKLOAD_CPU}/${exp}.json`, filter `[start_1, stop_1)`, shift so `start_1 → t=0`
- **SMT pair**: `cores/${WORKLOAD_CPU}/${exp}.json` + `cores/${ADJACENT_CPU}/${exp}.json`, sum consumption per matching timestamp, filter `[start_2, stop_2)`, shift so `start_2 → t=0`
- **Separate**: `cores/${WORKLOAD_CPU}/${exp}.json` + `cores/${TARGET_CPU}/${exp}.json`, sum per matching timestamp, filter `[start_3, stop_3)`, shift so `start_3 → t=0`

Three separate datasets are produced per experiment. Each is aggregated independently.

### Plotting

**Default (aggregate)**: three traces, one per phase, with mean ± IQR bands.  
**`--no-aggregate`**: each experiment's three phases as separate line groups.

Output: `$data_dir/experiment_results.png`

### Input arguments

| Argument | Description |
|---|---|
| `--data-dir` | Data directory (default: `data`) |
| `--workload-cpu` | WORKLOAD_CPU core index |
| `--adjacent-cpu` | ADJACENT_CPU core index |
| `--target-cpu` | TARGET_CPU core index (different physical core) |
| `--output` | Output PNG path |
| `--no-aggregate` | Plot individual experiment lines instead of aggregated |
| `--no-legend` | Suppress legend |
| `--remove-outliers` | Remove outlier experiments based on solo phase mean |

## Environment variables (SMT_ prefix)

| Variable | Default | Description |
|---|---|---|
| `SMT_PRE_STRESS` | 30 | Rest/idle between phases (seconds) |
| `SMT_POST_STRESS` | 30 | Idle after all phases (seconds) |
| `SMT_SETTLE` | 30 | In-stress settling per phase (seconds) |

`ADJACENT_CPU` is auto-detected; `TARGET_CPU` must not equal it.
Frequency is locked to `FREQUENCY` by `_reduce_noise`.
