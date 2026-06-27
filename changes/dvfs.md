# DVFS test script

## Rationale

Two modes serve different validation purposes:

**Energy-diff mode** (`--energy-diff`): compares two configurations on the same
core — max frequency × short duration vs half frequency × double duration. If
scaphandre correctly measures energy, the product `power × time` should be
larger at max frequency (energy diff visible in the bar chart).

**Validation mode** (default): runs repeated high→idle→low frequency cycles
with PID-tracked consumer extraction. Uses two long-lived stress-ng processes
(one on `DVFS_HIGH_CPU`, one on `DVFS_LOW_CPU`) controlled via `SIGSTOP`/
`SIGCONT` to avoid process-spawn overhead in scaphandre's measurement window.

## Approach

Separate script (`dvfs.sh`) that sources a shared `common.sh` for all reusable plumbing.
This was chosen over modifying `formula.sh` to be generic because the experiment runner
(dvfs frequency sweep vs test.sh C-state windows) is fundamentally different, and
conditionals for every divergence would harm maintainability.

## common.sh — shared plumbing

Extracted from the duplicated code across test.sh, compare.sh, formula.sh, setup.sh.
Sourced by all scripts; each keeps only its unique logic.

**Provided by common.sh:**

| Component | Description |
|---|---|
| `NOISY_SERVICES` | Service list (irqbalance, thermald, cron, ...) |
| `PRE_STRESS`, `OBSERVATION`, `WARMUP_DURATION`, `FREQUENCY` | Timing defaults (overridable via .env) |
| `_load_env()` | Source .env, validate WORKLOAD_CPU/IDLE_CPUS/IRQ_CPU, call `_parse_idle_cpus` and `_read_hw_freq`, derive STRESS_DURATION, compute IRQ/CPU masks |
| `_parse_idle_cpus()` | Parse IDLE_CPUS (comma/range) into IDLE_CPU_ARRAY |
| `_read_hw_freq()` | Read cpuinfo_min/max_freq for frequency restore range |
| `_check_isolcpus()` | Verify isolcpus/nohz_full are configured |
| `_check_governor()` | Verify userspace governor is available (fails with intel_pstate=disable instructions if not) |
| `_reduce_noise()` | Stop noisy services, swapoff, drop caches, disable ASLR, set userspace governor, disable turbo, reduce brightness, pin IRQs, lock frequency |
| `_restore_noise()` | Restore ASLR, re-enable C-states, restore frequency range, restore IRQ affinity, restart services, swapon |
| `_warmup()` | Warmup stress-ng run with C-state toggle |
| `_archive_all_existing()` | Archive existing data+results dirs to a timestamped archive — parameterized on output base |

**Each script keeps:**
- **test.sh**: `_init_dirs()`, `_run_experiment()`, `_run_plots()`, entry point
- **compare.sh**: `_init_dirs()`, `_run_experiment()`, `_run_plots()`, NUM_VERSIONS logic, entry point
- **formula.sh**: `TAGS`, `RESERVED_BIN_NAMES`, `_ensure_binaries()`, `_run_tag_plots()`, `_curate_graphs()`, `_report_metrics()`, entry point
- **setup.sh**: `_disable_cstates()`, `_enable_cstates()`, `_set_freq()`, `_reset_freq()`, `_pin_irqs()`, `_reset_irqs()`, entry point
- **dvfs.sh**: (see below)

## dvfs.sh — design

### Overview

Same structural pattern as formula.sh:
- `TAGS` array of scaphandre git branch names
- `_ensure_binaries()` compiles all tags upfront via cargo (identical to formula.sh)
- Archive existing dvfs/ data before starting
- For each tag: run N experiments → save data → plot → curate → report
- Plot-only mode (`./dvfs.sh plot [args]`) re-generates plots from existing data

Two mutually exclusive modes:

| Mode | Flag | Description |
|---|---|---|
| `energy-diff` | `--energy-diff [N]` | Bar-chart proof that high freq×short uses more energy than low freq×long |
| `validation` | *(default)* `<N>` | Multi-run: high-freq stressor on DVFS_HIGH_CPU → idle → low-freq stressor on DVFS_LOW_CPU, repeated DVFS_RUNS times, with PID-tracked consumer extraction |

Output directory structure:
```
dvfs/
├── data/{SYSTEM}/{tag}/{mode}/   # raw data, not version controlled
│   ├── timestamps.csv
│   ├── energy.json
│   ├── socket/*.json
│   ├── consumer/*.json
│   ├── host/*.json
│   ├── overhead/*.json
│   ├── cores/{core_id}/*.json
│   ├── cores_sum/*.json
│   ├── consumers/*.json          (validation mode only)
│   └── log
├── results/{SYSTEM}/{tag}/{mode}/ # curated plots
│   └── *.png
└── archive/{ts}/
    ├── data/
    └── results/
```

### Energy-diff mode

```
  start ─── PRE_STRESS idle ─── stressor_1 ─── rest ─── stressor_2 ─── POST_STRESS idle ─── end
                                  │                              │
                              max freq                      half freq
                           SETTLE duration                 SETTLE×2 duration
                           stress-ng on                    stress-ng on
                           WORKLOAD_CPU                    WORKLOAD_CPU
```

Compares two configurations on the same core (WORKLOAD_CPU):
- **Phase 1**: max frequency, short duration (`DVFS_STEP_DURATION`)
- **Phase 2**: half frequency, double duration (`DVFS_STEP_DURATION × 2`)

Timestamps: `start,stressor_1,stopped_1,stressor_2,stopped_2,end`
Plot: `scripts/dvfs_plot.py energy-diff` → `experiment_results.png`

### Validation mode (default)

Uses **two long-lived stress-ng processes** (one per core) controlled via `SIGSTOP`/`SIGCONT` instead of killing/restarting per run. Both stressors start **before scaphandre** so the tool registers them from its very first sample.

```
   [stressors start] ── PID cap. ── ── settle ── [scaph. starts] ── 2s ── [TS_START]
       t=0: high + low        2×PID_RETRIEVAL     DVFS_PRE_SCAPHANDRE - 2×PID_RETRIEVAL

   ─────── baseline (SETTLE×8, both running) ────── [SIGSTOP both] ─── DVFS_RUNS loop ──→
```

**Pre-scaphandre setup:**
1. Start high-freq stressor on `DVFS_HIGH_CPU` → `_record_stressor_pid` (sleeps `PID_RETRIEVAL`, writes PID)
2. Start low-freq stressor on `DVFS_LOW_CPU` → `_record_stressor_pid` (sleeps `PID_RETRIEVAL`, writes PID)
3. Settle for `DVFS_PRE_SCAPHANDRE − 2 × PID_RETRIEVAL` seconds (both stressors running)
4. Start scaphandre → 2s init → read both PIDs from files

**Per experiment** (`_run_experiment_validation`, receives PIDs as args):
1. `SIGCONT` both (first experiment: already running; subsequent: reanimate from prior STOP)
2. Record `TS_START`
3. Baseline: both stressors run for `SETTLE × 8` seconds (2 scaphandre samples at `samp_interval = SETTLE × 4`)
4. `SIGSTOP` both — end of registration
5. DVFS_RUNS loop: same `SIGCONT`/`SIGSTOP` pattern per phase as before

**Cleanup**: kill both long-lived stressors after all experiments complete (in entry point).

Timestamps CSV header (dynamic per `DVFS_RUNS`):
```
start,stressor_1_run_1,stopped_1_run_1,stressor_2_run_1,stopped_2_run_1,end_run_1,...
```

**PID capture**: `_record_stressor_pid tag cpu` — called in the entry point before scaphandre starts. Finds the `/usr/bin/stress-ng` parent by `--taskset $cpu` in cmdline, then its `stress-ng-cpu` child via `pgrep -P`. Two sequential calls (one per stressor), each with `sleep $PID_RETRIEVAL`.

### Consumer extraction (`_extract_dvfs_consumers`)

Reuses `extract.sh`'s `socket/{N}.json` output. For each experiment:
1. Read start timestamp from `timestamps.csv`, use next experiment's start (or far future) as end boundary
2. Load PID arrays from `high_frequency_pids.txt` and `low_frequency_pids.txt`
3. Streaming jq over `energy.json`: filter by timestamp window, match consumers by PID, emit `high_frequency_consumption` and `low_frequency_consumption`
4. Write to `consumers/{N}.json`

Plot: `scripts/plot.py --metrics high_frequency_consumption,low_frequency_consumption` → `consumption_high_low.png`

### Env variables

| Variable | Default | Description |
|---|---|---|
| `DVFS_HIGH_CPU` | `$WORKLOAD_CPU` | CPU for the high-frequency stressor (validation mode) |
| `DVFS_LOW_CPU` | first `$IDLE_CPUS` | CPU for the low-frequency stressor (validation mode) |
| `DVFS_PRE_SCAPHANDRE` | 30 | Settle time before scaphandre starts (stressors running, validation mode) |
| `SETTLE` | 30 | Base phase duration (seconds) |
| `DVFS_RUNS` | 2 | Number of high→idle→low runs per experiment |
| `DVFS_PRE_STRESS` | 30 | Idle before first stressor (energy-diff mode) |
| `DVFS_POST_STRESS` | `DVFS_PRE_STRESS` | Idle after stressors (energy-diff mode) |
| `DVFS_STEP_DURATION` | 30 | Stress duration per phase (energy-diff mode) |
| `WARMUP_DURATION` | 300 | Warm-up before experiments |

Frequency is set per-phase via `cpupower frequency-set` (package-wide).
C-states are toggled per-core before/after each phase.
