# DVFS test script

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
- For each tag: warmup → run N experiments → save data → plot → curate → report
- Plot-only mode (`./dvfs.sh plot [args]`) re-generates plots from existing data

Output directory structure:
```
dvfs/
├── data/{SYSTEM}/{tag}/      # raw data, not version controlled
│   ├── timestamps.csv
│   ├── energy.json
│   ├── socket/*.json
│   ├── consumer/*.json
│   ├── host/*.json
│   ├── overhead/*.json
│   ├── cores/{core_id}/*.json
│   ├── cores_sum/*.json
│   └── log
├── results/{SYSTEM}/{tag}/   # curated plots (subset copied from data)
│   └── *.png
└── archive/{ts}/
    ├── data/
    └── results/
```

### Plotting

Reuses the exact same plots as formula.sh (all metrics — socket, host, consumer, overhead, cores, cores_sum, expected, core_domain, avg_proportion_ratio). No new plot code needed; `extract.sh` and `scripts/plot.py` handle the data.

### DVFS experiment — per-experiment timeline

```
  C-states enabled on all CPUs
  │
  ├── [start] Record TS_START
  ├── [PRE_STRESS default 30s]
  │
  ├── [stressor] Launch stress-ng pinned to WORKLOAD_CPU (runs until end)
  │              Record TS_STRESSOR
  │              Set WORKLOAD_CPU freq → scaling_min_freq
  │              Set TARGET_CORE freq → scaling_max_freq
  │              Disable C-states on TARGET_CORE
  │
  ├── [step 1/4] Increase WORKLOAD_CPU freq, decrease TARGET_CORE freq
  │              Record TS_STEP_1
  │              Wait SETTLE_DURATION (default 60s)
  │
  ├── [step 2/4] Same pattern
  │              Record TS_STEP_2
  │              Wait SETTLE_DURATION
  │
  ├── [step 3/4] Same pattern
  │              Record TS_STEP_3
  │              Wait SETTLE_DURATION
  │
  ├── [step 4/4] Same pattern
  │              Record TS_STEP_4
  │              Wait SETTLE_DURATION
  │
  ├── [stressor killed] Record TS_STOP
  ├── [POST_STRESS default 30s]
  └── [end] Record TS_END
```

Frequencies are calculated evenly across the min-max range given DVFS_STEPS.

### New env variables

| Variable | Default | Description |
|---|---|---|
| `PRE_STRESS` | 30 | Idle before stressor starts (was 60 in formula) |
| `POST_STRESS` | 30 | Idle after stressor stops (separate from PRE_STRESS) |
| `SETTLE_DURATION` | 60 | Settling time between frequency steps |
| `DVFS_STEPS` | 4 | Number of frequency sweep steps |
| `TARGET_CORE` | IDLE_CPU_ARRAY[0] | Core whose frequency sweeps down (C-states disabled) |

### Frequency calculation

Simple linear interpolation between min and max freq:

```
freq_step = (freq_max - freq_min) / DVFS_STEPS

Workload core:  freq_min + step * freq_step
Target core:    freq_max - step * freq_step
```
