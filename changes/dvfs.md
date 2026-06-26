# DVFS test script

## Rationale

**Problem:** The hardware does not allow independent per-core frequencies in a shared
clock domain (package). Setting different frequencies on individual cores results
in the package picking the highest requested frequency — making a dual-core sweep
(FW↑, TGT↓) meaningless.

**New approach:** Set the **entire package** to a single frequency at each step
and sweep from high to low. To keep socket/core-domain power roughly constant
(the control variable), add **cumulative stressors** on additional cores as
frequency drops. This way, the total work (and thus total power) stays similar
across steps, and any per-core power reduction visible in scaphandre's data
can be attributed to the frequency change — validating that the tool correctly
detects DVFS transitions.

**Tighter frequency range:** Power scales super-linearly with frequency — a
full-range sweep (max → hardware min) causes massive power drops at the high
end that defeat the constant-power goal. To keep socket power stable, the
frequency range is tightened to an adjustable percentage of max:
`DVFS_MIN_PERCENT` (default 80%). The sweep goes from 100% down to this
percentage, keeping the power variation small enough that per-core effects
from frequency changes remain observable.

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

### Workload set (WI)

The set of cores used across the experiment's steps, in order:

```
WI = [WORKLOAD_CPU, IDLE_CPU_ARRAY[0], IDLE_CPU_ARRAY[1], ...]
```

| Step | Frequency | Core added |
|------|-----------|------------|
| 1 | max | WORKLOAD_CPU |
| 2 | max − 1× step | IDLE_CPU_ARRAY[0] |
| 3 | max − 2× step | IDLE_CPU_ARRAY[1] |
| … | ↓ | ↓ |
| N | max − (N−1)× step | IDLE_CPU_ARRAY[N−2] |

The number of steps is capped: `DVFS_NUM_STEPS = min(DVFS_STEPS, |WI|)`.
This makes the script **automatically adapt** to the number of available cores.

### Plotting

Reuses the exact same plots as formula.sh (all metrics — socket, host, consumer,
overhead, cores, cores_sum, expected, core_domain, avg_proportion_ratio). No new
plot code needed; `extract.sh` and `scripts/plot.py` handle the data.

### DVFS experiment — per-experiment timeline

```
  C-states enabled on all WI cores
  │
  ├── [start] Record TS_START
  ├── [DVFS_PRE_STRESS default 30s]
  │
  ├── [step 1/N] Set package freq → max
  │              Disable C-states on WI[0] (WORKLOAD_CPU)
  │              Launch stress-ng on WI[0]
  │              Record TS_STEP_1
  │              Wait DVFS_STEP_DURATION
  │
  ├── [step 2/N] Lower package freq by step_khz
  │              Disable C-states on WI[1] (first idle)
  │              Launch 2nd stress-ng on WI[1]
  │              Record TS_STEP_2
  │              Wait DVFS_STEP_DURATION
  │
  ├── [step 3/N] Lower package freq further
  │              Disable C-states on WI[2]
  │              Launch 3rd stress-ng on WI[2]
  │              Record TS_STEP_3
  │              Wait DVFS_STEP_DURATION
  │
  ├── … (repeat until DVFS_NUM_STEPS reached)
  │
  ├── [kill all stressors] Record TS_STOP
  ├── [DVFS_POST_STRESS default 30s]
  └── [end] Record TS_END
       Re-enable C-states on all WI cores
```

The stressor at step `i` has a timeout of `(N − i) × DVFS_STEP_DURATION + 10s`
so it survives until the kill point.

### Env variables

| Variable | Default | Description |
|---|---|---|
| `DVFS_PRE_STRESS` | 30 | Idle before first step starts |
| `DVFS_POST_STRESS` | 30 | Idle after all stressors stopped |
| `DVFS_STEP_DURATION` | 30 | Observation time per frequency/core configuration |
| `DVFS_STEPS` | 4 | Maximum number of frequency steps (capped to `\|WI\|` automatically) |
| `DVFS_MIN_PERCENT` | 80 | Minimum frequency as % of `cpuinfo_max_freq`. Sweep goes from 100% down to this. Tightens range to keep socket power stable. |
| `WARMUP_DURATION` | 300 | Warm-up duration before experiments |

### Frequency calculation

Read `cpuinfo_max_freq` from `WORKLOAD_CPU` (all cores in the same package
share the same limit). The floor is computed from `DVFS_MIN_PERCENT`:

```
max_freq = cpuinfo_max_freq  (from /sys/…/cpuinfo_max_freq)
min_freq = max_freq × DVFS_MIN_PERCENT / 100

step_khz = (max_freq − min_freq) / DVFS_NUM_STEPS

Step i (0-indexed, i ∈ [0, N−1]):
    freq_khz = max_freq − i × step_khz
    freq_mhz = freq_khz / 1000
    Set via: cpupower frequency-set -g userspace -u "${freq_mhz}MHz" -d "${freq_mhz}MHz"
```

Package-wide setting (no `-c` flag) ensures all cores in the package
operate at the same frequency.

Example with `DVFS_STEPS=4` and `DVFS_MIN_PERCENT=80`:

| Step | Frequency | % of max |
|------|-----------|----------|
| 1 | max_freq | 100% |
| 2 | max_freq − 1×step | 93.3% |
| 3 | max_freq − 2×step | 86.7% |
| 4 | max_freq − 3×step | 80% |
