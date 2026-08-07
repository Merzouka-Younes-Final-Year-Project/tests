# Power Attribution Validation Framework

A validation framework for evaluating per-process power attribution accuracy in [Scaphandre](https://github.com/hubblo-org/scaphandre) and [SmartWatts](https://github.com/powerapi-ng) (PowerAPI). The Scaphandre suite (this document) tests how different Scaphandre versions handle **DVFS**, **SMT**, **contention**, **C-states**, **overhead**, and **end-to-end attribution**; the `smartwatts/` directory runs the same experiment families against the SmartWatts formula stack — see [SmartWatts Experiments](#smartwatts-experiments).

## Quick Start

```bash
# 1. Copy and configure environment
cp .env.example .env

# 2. Set up Python virtual environment
./setup.sh

# 3. Run a single experiment (smoke test)
./test.sh 1

# 4. View results
ls data/consumption_*.png
```

## Requirements

- **Linux** with `isolcpus` and `nohz_full` kernel boot parameters for the workload CPU
- `userspace` CPU governor support (add `intel_pstate=disable` if needed)
- `stress-ng` in `./stress-ng` (bundled or built)
- Scaphandre source in `../scaphandre/` (for experiment scripts that auto-compile)
- `cpupower`, `jq`, Python 3 venv

## Configuration

Copy `.env.example` to `.env` and set the CPU topology for your system:

| Variable | Required | Purpose |
|----------|----------|---------|
| `WORKLOAD_CPU` | Yes | Logical CPU for the stress-ng workload |
| `IDLE_CPUS` | Yes | CPUs whose C-states are toggled (comma/range, e.g. `1,3-5,7`) |
| `IRQ_CPU` | Yes | CPU pinned for all hardware IRQs |
| `SYSTEM` | Yes | Hardware identifier (`amd` or `intel`) for output paths |
| `FREQUENCY` | Yes | Locked frequency for the workload core (MHz) |

Optional timing and experiment-specific variables are documented in `.env.example`.

## Experiment Scripts

### `test.sh` — Core C-state experiment

Runs N back-to-back experiments with stress-ng on the workload core while toggling C-states on idle cores.

```bash
./test.sh 30      # Run 30 experiments
./test.sh plot    # Regenerate plots from existing data
```

**Per-experiment timeline:**
```
|<- PRE_STRESS ->|<- OBSERVATION ->|<- OBSERVATION ->|<- OBSERVATION ->|<- PRE_STRESS ->|
idle             stressor starts   C-states OFF      C-states ON       stressor killed  idle
```

**Timestamps:** `start, stressor, disabled, enabled, stopped, post_stop`

Run each experiment script with the `plot` subcommand to regenerate plots.

### `formula.sh` — Multi-formula evaluation

Evaluates multiple Scaphandre builds (different energy attribution formulas) by running the full `test.sh` pipeline for each.

```bash
./formula.sh 30         # 30 experiments per formula tag
./formula.sh plot       # Regenerate plots
```

Auto-compiles missing binaries from `../scaphandre/` by checking out matching Git tags.

**Output:** `formula/data/{SYSTEM}/{tag}/` — full dataset per tag; `formula/results/{SYSTEM}/{tag}/` — curated plots + metrics.

### `compare.sh` — Two-version comparison

Compares `bin/v1` and `bin/v2` with a **randomised interleaved schedule** to mitigate thermal and idle-history bias.

```bash
./compare.sh 30         # 30 experiments per version
./compare.sh plot       # Regenerate plots
```

**Output:** `versions/1/` and `versions/2/` — full datasets with plots.

### `dvfs.sh` — DVFS experiments

Two modes:

- **`--energy-diff`**: Bar chart proving high-frequency workloads consume more energy than low-frequency ones even when running for less time.
- **`<N>` (validation)**: Multi-run experiment using long-lived stressors controlled via `SIGSTOP`/`SIGCONT`, with a sampling interval long enough to span both phases — forces attribution to rely on execution information rather than observed input changes.

```bash
./dvfs.sh --energy-diff 5    # 5 energy-diff experiments
./dvfs.sh 10                  # 10 multi-run experiments
./dvfs.sh plot                # Regenerate plots
```

**Output:** `dvfs/data/{SYSTEM}/{tag}/{mode}/`; `dvfs/results/{SYSTEM}/{tag}/{mode}/`.

### `smt.sh` — SMT validation

Four workloads run simultaneously: two as an SMT pair on one physical core, two on separate cores. Validates that the model distinguishes SMT-sharing (lower combined power) from separate execution.

```bash
./smt.sh 30          # 30 experiments per tag
./smt.sh plot        # Regenerate plots
```

### `contention.sh` — Contention resilience

A steady background stressor runs while a bursty stressor on a different core creates power surges. Validates that the co-runner's attributed power remains stable.

```bash
./contention.sh 30   # 30 experiments per tag
./contention.sh plot # Regenerate plots
```

### `overhead.sh` — Overhead measurement

Measures Scaphandre's own power consumption by comparing RAPL package power before and after starting the tool, with non-essential cgroups frozen.

```bash
./overhead.sh 10     # 10 experiments per tag
./overhead.sh plot   # Regenerate plots
```

### `validation.sh` — End-to-end attribution (METRION-inspired)

Quantifies attribution error by comparing Scaphandre's per-process attribution to the actual power delta of a single controlled workload, using cgroup freezing and idle baseline subtraction.

```bash
./validation.sh 20           # 20 experiments per tag
./validation.sh plot         # Regenerate plots
./validation.sh extract      # Re-extract + recompute metrics from existing data
```

**Output:** `validation/data/{SYSTEM}/{tag}/`; `validation/results/{SYSTEM}/{tag}/metrics`.

## SmartWatts Experiments

The [`smartwatts/`](smartwatts/) directory is a parallel validation stack based on PowerAPI SmartWatts: `hwpc-sensor` (RAPL + perf counters) → MongoDB → `smartwatts-formula` (per-process power models) → CSV PowerReports. It reuses the same shared infrastructure (`tests/.env`, `common.sh`, `scripts/plot.py`, `report_*.py`).

| Script | Tests |
|--------|-------|
| `smartwatts/test.sh` | Core C-state experiment (stressor + C-state toggling on idle cores) |
| `smartwatts/formula.sh` | Multi-variant runner: full pipeline per formula config tag |
| `smartwatts/validation/per-core-freq-error.sh` | Attribution error: other cores min → max → min frequency, workload core pinned; per-phase metrics |
| `smartwatts/smt.sh` | SMT validation: 4 concurrent stressors, cgroup-scope matched |
| `smartwatts/overhead.sh` | SmartWatts' own power consumption via independent RAPL recorder |
| `smartwatts/validation/general.sh` | End-to-end attribution vs RAPL power delta (METRION-inspired) |

```bash
./smartwatts/test.sh 30           # 30 experiments (same pattern for the others)
./smartwatts/validation/general.sh extract  # re-match consumers to power from saved data
./smartwatts/<script>.sh plot     # regenerate plots/metrics
```

**Output:** each script archives into `smartwatts/<script>/data/{SYSTEM}/{tag}/` (full dataset) and `smartwatts/<script>/results/{SYSTEM}/{tag}/` (curated plots + metrics).

Configuration (compose files, formula configs, `.env` variables) and per-experiment design are documented in `smartwatts/README.md` and `smartwatts/docs/`.

## Noise Reduction

Before each experiment run, `common.sh`'s `_reduce_noise` applies:

- Noisy services stopped (irqbalance, NetworkManager, cron, bluetooth, thermald, etc.)
- Swap disabled, page cache dropped, ASLR disabled
- All CPUs set to `userspace` governor, turbo boost disabled (driver-aware, MSR fallback)
- Workload core frequency locked to `$FREQUENCY`
- Hardware IRQs pinned to `$IRQ_CPU`
- Screen brightness reduced
- 10-second settling period

All changes are reverted by `_restore_noise` after the run.

Select scripts apply additional measures:

- **Overhead & validation**: Non-essential cgroups frozen
- **Contention**: All cores capped to min frequency under `ondemand` governor (target + SMT sibling exempted)

## Plotting

### `plot.sh` — Convenience wrapper

Auto-detects available data subdirectories and invokes `plot.py` for each:

```bash
./plot.sh data                                   # Common plots
./plot.sh data --type dvfs                       # + DVFS-specific plots
./plot.sh data --type smt                        # + SMT-specific plots
./plot.sh data --no-aggregate --agg median       # Pass extra args to plot.py
```

### `scripts/plot.py` — Core plotting engine

```bash
venv/bin/python scripts/plot.py \
  --data-dir data \
  --input-dir data/socket \
  --metrics consumption,activation,idle,background \
  --output plots/consumption_socket.png
```

**Key flags:** `--no-aggregate` (individual traces), `--agg median` (robust aggregation), `--metrics` (comma-separated), `--experiments 1-5,8` (subset).

### Plot directory layout

| Directory | Metrics | Description |
|-----------|---------|-------------|
| `socket/` | `consumption, activation, idle, background` | Socket-level power breakdown |
| `socket/` | `core_domain_consumption` | Core-only subset of socket power |
| `host/` | `consumption, activation, idle, background` | Host-level power (incl. DRAM, GPU) |
| `consumer/` | `consumption` | Aggregate stress-ng process consumption |
| `overhead/` | `consumption` | Scaphandre's own consumption |
| `cores/{id}/` | `consumption, proportion, coefficient` | Per-core raw power, share fraction, RAPL coefficient |
| `cores_sum/` | `cores_sum, reference` | Sum-of-cores vs socket reference |
| `consumers/` | Experiment-specific (DVFS, SMT, contention) | PID-matched per-timestamp records |
| `validation/` | `consumer_consumption, consumption` | Attributed vs measured power delta |

### Derived per-core plots

For each core directory: `proportion.png`, `coefficient.png`, `coef_diff_vs_power_change.png`, `proportion_ratio.png`.

## Data Flow

```
test.sh / formula.sh / compare.sh
        │
        ├── bin/scaphandre ──► data/energy.json  (raw JSON stream)
        │
        └── extract.sh ──► data/socket/{N}.json
                           data/consumer/{N}.json
                           data/host/{N}.json
                           data/overhead/{N}.json
                           data/cores/{id}/{N}.json
                                 │
                                 └── plot.py ──► consumption_*.png
                                 └── report_error.py ──► metrics
```

Experiment-specific scripts add extra extraction steps for PID-matched consumer records (SMT, DVFS, contention, validation).

## Utility Scripts

| Script | Purpose |
|--------|---------|
| `setup.sh` | Apply/tear down test environment (C-states, frequency, IRQ pinning) |
| `extract.sh` | Parse raw `energy.json` into per-metric, per-experiment JSON files |
| `cleanup.sh` | Remove temporary files |
| `backup.sh` | Archive experiment data |
| `utility/c-state.sh` | C-state inspection helper |
| `utility/workload-vs-idle.sh` | Compare workload vs idle core power |
| `utility/validate-report.py` | Cross-experiment validation summary |
| `scripts/dvfs_plot.py` | Energy-diff bar chart for DVFS |
| `scripts/record_rapl.py` | Independent RAPL recorder for overhead tests |
| `scripts/report_error.py` | Error metrics (MAPE, WAPE, relative error) |
| `scripts/report_overhead.py` | Overhead metrics and attribution ratio |
| `scripts/stats_utils.py` | Robust mean (IQR-based) utility |
| `scripts/formula_result_agg.py` | Aggregate formula results across tags |
| `scripts/validate_cores.py` | Sum-of-cores validation |
| `scripts/agg_cores.py` | Per-core derived metrics aggregation |

## Documentation

Detailed documentation for each experiment type and design decisions is in `docs/`:

| File | Covers |
|------|--------|
| `docs/approach.md` | Full testing methodology, test machines, noise reduction, timing design |
| `docs/framework.md` | Framework overview, experiment rationale, results |
| `docs/noise.md` | Noise reduction techniques (general + per-script) |
| `docs/plotting.md` | Plotting pipeline details and CLI flags |
| `docs/timing.md` | Timing refactor rationale |
| `docs/dvfs.md` | DVFS experiment design and data layout |
| `docs/smt.md` | SMT experiment design and data layout |
| `docs/contention.md` | Contention experiment design and data layout |
| `docs/overhead.md` | Overhead measurement design and data layout |
| `docs/validation.md` | Validation experiment design, matching, and metrics |

SmartWatts experiments are documented in `smartwatts/README.md` (orientation)
and `smartwatts/docs/` (one page per script: stack, test, formula, attr, smt,
overhead, validation).

## Repository Structure

```
├── .env / .env.example     System configuration
├── bin/                    Scaphandre binaries (per-tag and v1/v2)
├── common.sh               Shared functions (noise reduction, warmup, archive)
├── test.sh                 Core C-state experiment
├── formula.sh              Multi-formula evaluation
├── compare.sh              Two-version comparison
├── dvfs.sh                 DVFS experiments
├── smt.sh                  SMT validation
├── contention.sh           Contention resilience
├── overhead.sh             Overhead measurement
├── validation.sh           End-to-end validation
├── plot.sh                 Plotting convenience wrapper
├── scripts/                Python plotting and analysis scripts
├── utility/                Additional helper scripts
├── docs/                   Detailed documentation
├── data/                   Experiment output (working directory)
├── formula/                Multi-formula results
├── versions/               Comparison results
├── dvfs/    smt/    contention/    overhead/    validation/
│                          Experiment-specific data and results
├── smartwatts/             SmartWatts (PowerAPI) validation stack
│   ├── test.sh  formula.sh  smt.sh  overhead.sh
│   ├── docker-compose-{amd,intel}.yaml    config_smartwatts*.json
│   ├── docs/               SmartWatts-specific documentation
│   ├── data/               Stack CSV output (sensor PowerReports)
│   ├── validation/         Validation scenarios
│   │   ├── general.sh  per-core-freq-error.sh  chaos.sh
│   │   └── general/  per-core-freq-error/  chaos/
│   │                      Scenario-specific experiment/ data+results
│   └── formula/  overhead/
├── plots/                  Generated plots
└── venv/                   Python virtual environment
```
