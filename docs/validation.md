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
| `VALIDATION_WORKLOAD_CPU` | Logical CPU running the validation stressor; coefficient diagnostics inspect this CPU first |
| `VALIDATION_PRE_STRESS` | Idle settle before stress and recovery after stress (default: 60) |
| `VALIDATION_OBSERVATION` | Stress observation window (default: 60) |
| `VALIDATION_POLICY_SETTLE` | Settle time after applying the stable validation CPU policy before Scaphandre starts (default: 10) |
| `VALIDATION_OBSERVER_CPU` | CPU to pin the power meter to for v_validation (defaults to `$TARGET_CPU` from `.env`) |
| `VALIDATION_MASK` | CPU mask for workqueue pinning, restricts background kworkers to housekeeping CPUs (default: `11` = CPUs 0 and 4) |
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

After all tags complete, `./utility/validate-report.py` is run against
`data/{SYSTEM}/` and the output is saved to `data/{SYSTEM}/summary`. The
`validation.sh` script is also copied to `data/{SYSTEM}/validation.sh` so
each run's exact script version is preserved alongside its data. Both are
automatically archived on the next run by `_archive_all_existing`.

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

### Validation-Specific CPU Policy

After the general noise-reduction measures (`_reduce_noise`), the validation
pipeline applies a three-step CPU policy before Scaphandre starts:

1. **All cores except the workload CPU** are set to the `userspace` governor
   at the hardware minimum frequency (`HW_FREQ_MIN_MHZ`). This keeps background
   power at a predictable, minimal level and prevents unrelated cores from
   ramping up.
2. **Turbo boost is enabled** globally, so the workload core can reach its full
   dynamic range under the `ondemand` governor.
3. **The workload CPU** is set to the `ondemand` governor with the full
   hardware frequency range (`HW_FREQ_MIN_MHZ` – `HW_FREQ_MAX_MHZ`). Its SMT
   sibling remains at `userspace` with the minimum frequency, matching the
   other non-workload cores. C-states are enabled on all cores throughout.

A `VALIDATION_POLICY_SETTLE`-second pause follows before Scaphandre starts, to
let the system stabilise after the frequency transitions.

The validation stressor runs on `VALIDATION_WORKLOAD_CPU`. Its auto-detected
SMT sibling (`VALIDATION_WORKLOAD_ADJACENT`) is recorded for diagnostics but
is not taken offline: on AMD Zen 2, offlining one SMT sibling can stop
APERF/MPERF from advancing for the whole physical core, which invalidates
workload-core coefficient readings.

### Observer CPU Pinning

During early experiments we found that our eBPF-based power meter's own
overhead caused measurable variability in the power readings: Scaphandre ran
on the same IRQ-dedicated core as system processes, competing for CPU time and
perturbing the measurement. To reduce this variance, the pipeline includes an
**observer CPU pinning** step for the `v_validation` tag:

- **`v_validation`** — Scaphandre is pinned to `VALIDATION_OBSERVER_CPU` (a
  dedicated housekeeping core) via `taskset`, isolating it from the workload
  and from system IRQ handling.
- **`v1` (old Scaphandre)** — Scaphandre runs unbound, matching its original
  deployment pattern.

The observer CPU defaults to `$TARGET_CPU` from the `.env` file and can be
overridden via `VALIDATION_OBSERVER_CPU`. This pinning is not applied to `v1`
because it was found to impact the old version's results differently
(unbinding produced more favourable accuracy for `v1`).

---

## Consumer-to-Power Matching & Idle Baseline

The reference (ground truth) field differs between tags:

- **`v1` (old Scaphandre)** uses **host-level `consumption`** — old Scaphandre
  only supports the package-level RAPL domain. On AMD systems (which lack
  `psys`), host-level consumption defaults to package power, so this matches
  what old Scaphandre "sees".
- **`v_validation` (our approach)** uses **socket-level
  `core_domain_consumption`** when available, falling back to socket
  `consumption`. The core power domain is the most relevant reference for a
  CPU-bound workload, and our model operates on that domain.

For each experiment `{N}`:

1. Read the idle window `[start, stress_start)` from `timestamps.csv`.
2. Compute `idle_mean` = **robust mean (IQR-based)** of the selected reference
   field across socket/host records in that window. Outliers beyond Q1 − 1.5×IQR and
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

If the stress-window reference delta is non-positive, the script warns that MAPE
is invalid for that run. The value is not clamped because a negative delta means
the hardware/configuration did not produce a usable ground-truth reference.

### Coefficient Diagnostics

After extraction, `_diagnose_workload_core_coefficients` checks that the
workload CPU's RAPL coefficient does not collapse during the stress window.
The mean and minimum coefficient during idle and stress phases are computed;
if the stress-phase coefficient (or its minimum) drops below 20% of the idle
mean, a warning is raised. A collapsed coefficient indicates that the CPU is
not ramping as expected — e.g. because of thermal throttling, a misconfigured
governor, or an SMT-sibling offline issue on Zen 2.

The sibling's stress-phase mean is also reported for reference. This
diagnostic runs silently on healthy data.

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

3. **WAPE** — `report_error.py --metric wape` computes
   `sum(|reference - field|) / sum(|reference|) * 100` across all
   matched records. Unlike MAPE (which averages per-record ratios and
   can be sensitive to very small reference values), WAPE weights each
   record by its reference magnitude, making it more robust to outliers.
   Samples with `reference <= 0` are excluded from both MAPE and WAPE.

---

## Results

The table below summarises the validation results from 20 experiments per tag
on the AMD system (workload CPU 5, SMT sibling 1). The **pinned** configuration
uses the observer CPU pinning described above; the **unpinned** configuration
runs without it.

| Configuration | Metric | Our approach (v_test) | Old Scaphandre (v1) |
|---|---|---|---|
| Pinned | Attribution ratio | **97.13%** | 89.90% |
| Pinned | Relative error (signed) | +2.87% | +10.10% |
| Pinned | MAPE | **9.10%** | 10.14% |
| Pinned | WAPE | **10.37%** | 11.46% |
| Unpinned | MAPE | **17.45%** | 18.53% |
| Unpinned | WAPE | **17.30%** | 21.31% |

Our approach achieves near-perfect attribution (97.13% vs. 89.90%) and
outperforms old Scaphandre on both MAPE and WAPE in both configurations. The
improvement is most pronounced on WAPE in the unpinned configuration (17.30%
vs. 21.31%), where the old version's systematic undershoot (attribution ratio
81.23%) is more penalised.

See `docs/thesis/validation.md` for the full per-experiment breakdown.

---

## Data Directory Structure

```
validation/data/{SYSTEM}/{tag}/
├── timestamps.csv              Experiment phase timestamps
├── run_metadata.env            Validation CPU, sibling, policy, and frequency metadata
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

validation/data/{SYSTEM}/
├── summary                     Per-tag per-experiment metrics + cross-experiment aggregates
├── validation.sh               Copy of validation.sh saved after the run

validation/results/{SYSTEM}/{tag}/
├── metrics                     Attribution ratio + relative error + WAPE
├── consumption_*.png           Curated plots
└── consumption_core_idle_*.png Idle core consumption plot
```

See `docs/plotting.md` for common plots.
