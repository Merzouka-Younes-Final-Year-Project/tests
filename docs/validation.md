# Validation Experiments

## Test Scenario

### Rationale

Scaphandre attributes power consumption to individual processes based on a
CPU-time model. The validation experiment tests how accurately this attribution
matches the actual power draw of a controlled workload. By running a single
stress-ng instance pinned to a dedicated core and comparing its attributed
consumption to the total power delta measured on the socket/core domain, we
quantify the attribution error.

This follows the **METRION** framework :

1. **Cgroup freezing** — non-essential cgroups are frozen to eliminate
   background OS noise during measurement.
2. **Idle baseline subtraction** — power measured before the workload starts
   is subtracted from active-phase power to isolate the workload-only delta.
3. **Relative error** — `(attributed - delta) / delta * 100` as the primary
   accuracy metric.

### Experiment Flow

```
Non-essential cgroups frozen
│
├── [start] Idle baseline (VALIDATION_PRE_STRESS s)
│
├── [stress_start] stress-ng pinned to WORKLOAD_CPU (VALIDATION_OBSERVATION s)
│
├── [stress_stop] Idle recovery (VALIDATION_PRE_STRESS s)
│
└── [end]
```

Timestamps: `start, stress_start, stress_stop, end`

No warmup is performed — the system reaches thermal equilibrium during the
noise-reduction setup and cgroup freeze.

### Key Environment Variables

| Variable | Role |
|---|---|
| `VALIDATION_PRE_STRESS` | Idle settle before stress and recovery after stress (default: 60) |
| `VALIDATION_OBSERVATION` | Stress observation window (default: 60) |
| `ESSENTIAL_CGROUPS` | Cgroups excluded from freezing (default: `init.scope system.slice user.slice`) |

---

## Usage

```bash
./validation.sh <N>               # Run N experiments per tag (full pipeline)
./validation.sh plot [ARGS]       # Re-generate plots from existing data
./validation.sh extract           # Re-extract validation entries and recompute
                                  # metrics from existing socket/consumer data
                                  # without re-running experiments
```

`extract` is useful when iterating on the matching logic or IQR parameters
without re-running the entire experiment pipeline.

---

## Noise Reduction

The script applies two layers of noise reduction:

1. **General** (`_reduce_noise` from `common.sh`) — frequency locked at
   `$FREQUENCY` MHz, turbo disabled (driver-aware, with MSR fallback), ASLR
   disabled, swap off, IRQs pinned to `IRQ_CPU`, noisy services stopped, 10s
   settling period. See `docs/noise.md` §1 for details.

2. **Cgroup freezing** (`_freeze_cgroups`) — inspired by METRION. Every
   child cgroup under `/sys/fs/cgroup/` is frozen except those in
   `ESSENTIAL_CGROUPS`. This prevents daemon wakeups, periodic timers, and
   desktop processes from perturbing power readings. `user.slice` is kept
   running so the terminal and script logging are not interrupted.

After the experiment, cgroups are thawed and `_restore_noise` reverts all
changes.

### Validation-Specific Frequency Capping

After `_reduce_noise` locks the experiment core to `$FREQUENCY` MHz, the
validation pipeline switches the system to the `ondemand` governor and caps
**all non-workload cores** to half the hardware maximum frequency
(`HW_FREQ_MAX_MHZ / 2`). The validation stressor CPU
(`VALIDATION_WORKLOAD_CPU`) and its auto-detected SMT sibling
(`VALIDATION_WORKLOAD_ADJACENT`) are exempted from this cap and keep the full
hardware range (`HW_FREQ_MIN_MHZ` – `HW_FREQ_MAX_MHZ`). C-states are disabled
system-wide (`cpupower idle-set -D 0`), then re-enabled only on the two exempt
cores.

This reduces background power variability while still allowing the workload
under test to scale its frequency.

---

## Consumer-to-Power Matching & Idle Baseline

For each experiment `{N}`:

1. Read the idle window `[start, stress_start)` from `timestamps.csv`.
2. Compute `idle_mean` = **robust mean (IQR-based)** of
   `core_domain_consumption` (falls back to `consumption` if null) across
   socket records in that window. Outliers beyond Q1 − 1.5×IQR and
   Q3 + 1.5×IQR (Tukey's fences) are removed before averaging, preventing
   transient power spikes from skewing the baseline.
3. Read consumer and socket records in `[stress_start, stress_stop)`.
4. Join by timestamp — each matched record gets `consumer_consumption`
   (sum of all consumers at that timestamp) and `consumption` =
   socket value − `idle_mean`.

Output: `data/validation/{N}.json` — array of `{timestamp, consumer_consumption, consumption}`.

The `consumption` field represents the **workload-only power delta** (METRION
approach): the power attributed to the stress-ng process should match this
value, since it is the only significant consumer beyond the idle baseline.

---

## Metric Reports

After plotting, `_report_metrics` writes to `results/metrics`:

1. **Attribution ratio** — `report_overhead.py --no-timestamps` computes
   the mean of `consumer_consumption / consumption * 100` across all
   matched records. Per-experiment means use the IQR robust mean to
   discard outlier readings before averaging (configurable via
   `--iqr-factor`, default 1.5).

2. **Relative error & MAPE** — `report_error.py --metric relative_error` computes
   `(reference - field) / reference * 100` per record (i.e.
   `(consumption - consumer_consumption) / consumption * 100`), averaged across
   the stress window using the same IQR robust mean. Both signed relative_error
   and absolute (MAPE) are reported. This mirrors METRION's error metric.

---

## Data Directory Structure

```
validation/data/{SYSTEM}/{tag}/
├── timestamps.csv              Experiment phase timestamps
├── energy.json                 Raw scaphandre output
├── log                         Scaphandre stderr
├── socket/{N}.json             Per-experiment socket-level data
├── consumer/{N}.json           Per-experiment consumer records
├── validation/{N}.json         Matched consumer-vs-delta records
├── host/{N}.json               Per-experiment host-level data
├── overhead/{N}.json           Per-experiment scaphandre overhead
├── cores/{id}/{N}.json         Per-experiment per-core data
├── cores_sum/{N}.json          Sum-of-cores validation
└── old/                        Archived previous runs

validation/results/{SYSTEM}/{tag}/
├── metrics                     Attribution ratio + relative error
├── consumption_*.png           Curated plots
└── consumption_core_idle_*.png Idle core consumption plot
```

See `docs/plotting.md` for common plots.
