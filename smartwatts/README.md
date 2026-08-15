# SmartWatts Validation Stack

A PowerAPI-based validation stack for evaluating per-process power
attribution accuracy in **SmartWatts**, the same experiment families as the
Scaphandre framework: **C-states**, **attribution**, **SMT**, **overhead**,
and **end-to-end validation** — plus a **multi-variant runner**.

The stack is:

```
hwpc-sensor ──(HWPCReports)──> MongoDB ──(HWPCReports)──> smartwatts-formula ──(PowerReports)──> ./data/*.csv
```

`hwpc-sensor` samples RAPL + perf counters and pushes reports into MongoDB;
`smartwatts-formula` pulls them, computes per-process power estimates, and
appends each result as a CSV row — one file per process scope (cgroup
hierarchy) under `smartwatts/data/`.

## Requirements

- **Linux on real hardware** — RAPL and perf counters don't work in a VM.
- **Docker + docker compose** — `sudo` likely required (`hwpc-sensor` runs
  `--privileged --pid=host`).
- **`tests/.env`** configured (`SYSTEM`, `WORKLOAD_CPU`, `IDLE_CPUS`,
  `IRQ_CPU`, ...) — all scripts source `tests/common.sh`.
- `stress-ng` in `./stress-ng` (bundled or built), `cpupower`, `jq`, and the
  Python venv from the parent `tests/` repo.
- Kernel boot parameters (`isolcpus`, `nohz_full`) and `userspace` governor
  support for the experiment scripts, as for the Scaphandre framework.

## Quick Start

```bash
# 1. One-time directory setup
mkdir -p smartwatts/data smartwatts/reporting
chmod 777 smartwatts/data

# 2. Start the stack manually (or let an experiment script do it)
docker compose -f smartwatts/docker-compose-${SYSTEM}.yaml up -d

# 3. Watch CSVs land
ls smartwatts/data/
tail -f smartwatts/data/sensor-rapl/PowerReport.csv

# 4. Stop
docker compose -f smartwatts/docker-compose-${SYSTEM}.yaml down
```

Experiment scripts start and stop the stack themselves; the manual flow is
for inspection only.

## Configuration

| File | Purpose |
|---|---|
| `docker-compose-intel.yaml` | Intel compose stack (Comet Lake core events) |
| `docker-compose-amd.yaml` | AMD compose stack (AMD core events) |
| `config_smartwatts.json` | Formula config, 1 kHz sensor sampling |
| `config_smartwatts_dvfs.json` | Formula config, 240 kHz sampling for short DVFS-style phases |

`$SYSTEM` in `tests/.env` selects which compose file every script uses.
All configuration details, the CSV naming behaviour, and the `filedb`
alternative are documented in `docs/stack.md`.

## Experiment Scripts

Every script shares the same shape: `./smartwatts/<script>.sh <N>` runs N
experiments (noise reduction → stack up → stress/observe → stack down →
extraction → plots/metrics), and `./smartwatts/<script>.sh plot` regenerates
plots and metrics from existing data. Results land in
`<script>/data/{SYSTEM}/{tag}/` (full dataset) and
`<script>/results/{SYSTEM}/{tag}/` (curated plots + metrics).

The `validation/*.sh` scripts split collection from offline inference:
`collect <N>` only captures sensor CSVs, `infer [images...]` replays them
through the formula into `data/<SYSTEM>/<tag>/`, and `result`/`plot` compute
metrics/plots into `results/<SYSTEM>/<tag>/`. `all <N>` chains all four steps
and archives any previous run (`--no-archive` prompts before deleting).
`--system <sys>` selects the `experiment/<sys>/` tree.

| Script | What it tests | Timeline timestamps |
|---|---|---|
| `test.sh` | Core C-state experiment: stressor on `WORKLOAD_CPU`, C-states toggled on `IDLE_CPUS` | `start, stressor, disabled, enabled, stopped, post_stop` |
| `formula.sh` | Multi-variant runner: full `test.sh` pipeline per config tag | (as `test.sh`) |
| `validation/per-core-freq-error.sh` | Attribution error: all cores min → max → min frequency while workload core stays at min; per-phase cgroup-scope metrics | `start, phase1_start/stop, phase2_start/stop, end` |
| `validation/chaos.sh` | Chaos orchestration (random CPU/frequency/dvfs phases) with periodic `all-idle`/`single-busy` validation windows | `manifest.csv`/`run_metadata.env` per run |
| `smt.sh` | SMT validation: 4 concurrent stressors (SMT pair vs 2 separate cores), cgroup-scope matched | `start, stressor_start, stressor_stop, end` |
| `overhead.sh` | SmartWatts' own power: RAPL recorder before/after stack start, cgroups frozen | `start, enable, end` |
| `validation/general.sh` | End-to-end attribution vs RAPL power delta (METRION-inspired, idle baseline) | `start, stress_start, stress_stop, end` |

### Quick reference

```bash
./smartwatts/test.sh 30          # 30 C-state experiments
./smartwatts/formula.sh 30       # 30 experiments per formula tag
./smartwatts/validation/per-core-freq-error.sh collect 30   # capture sensor CSVs only
./smartwatts/validation/per-core-freq-error.sh all 30       # collect + infer + result (archives old run)
./smartwatts/smt.sh 30           # 30 SMT experiments
./smartwatts/overhead.sh 10      # 10 overhead measurements
./smartwatts/validation/general.sh collect 20   # 20 validation experiments (sensor CSVs)
./smartwatts/validation/general.sh all 20 vmerv/smartwatts:xgboost   # collect + infer (xgboost) + result
./smartwatts/validation/chaos.sh result         # compute metrics from already-inferred data
./smartwatts/validation/general.sh summary      # summary.csv/md: aggregate table across all formula versions
./smartwatts/validation/chaos.sh plot           # regenerate plots/metrics for any script
```

Validation offline commands (chaos.sh/general.sh/per-core-freq-error.sh):
`collect <N>`, `all [--no-archive] <N> [images...]`, `infer [images...]`,
`process [images...]` (infer + result + summary), `result [images...]`,
`summary [images...]`, `plot [images...]` — all accept `--system <sys>`;
`result`/`summary` run inference automatically for any image that lacks output.
`summary` writes a top-level `results/<SYSTEM>/summary.csv` + `summary.md`
table (one row per formula version, aggregate metrics only, all tags with
results) and also auto-computes any missing inference/results first. Default
images are the script-level `INFER_IMAGES` (vmerv/smartwatts:xgboost +
vmerv/smartwatts:v1), overridable on the CLI (duplicate tags are rejected).

Summary metrics are **MAPE**, **WAPE (grand total)** and **WAPE (average per
experiment)** — all non-negative aggregates, so per-record signs never cancel.
For chaos, each of the three comparison families (`attribution`, `containers`,
`host`) contributes these three columns; for whole-run `containers`/`host`
comparisons, idle-capable formula variants (those emitting a `sensor-idle`
report) have their idle power added back to the estimate sums so the reference
is raw RAPL (v1/per_cpu_inference are compared directly).

Run scripts from the repo root (as `formula.sh` does) or from
`smartwatts/` — the working directory receives `data/` and `extracted/`.

## .env Variables

Shared (required by all scripts):

| Variable | Purpose |
|---|---|
| `SYSTEM` | Hardware identifier (`amd`/`intel`) selecting the compose file |
| `WORKLOAD_CPU` | Logical CPU for the stressor |
| `IDLE_CPUS` | Idle CPUs (C-state targets) |
| `IRQ_CPU` | CPU pinned for all hardware IRQs |
| `FREQUENCY` | Locked frequency for the workload core (MHz) |
| `PRE_STRESS`, `OBSERVATION`, `WARMUP_DURATION` | Timing (s) |

Experiment-specific (see each script's header or `docs/`):

| Variable | Used by | Default |
|---|---|---|
| `SMT_WORKLOAD_CPU`, `SMT_SEPARATE_CPU_1`, `SMT_SEPARATE_CPU_2` | `smt.sh` | `WORKLOAD_CPU`, `TARGET_CPU`, — |
| `SMT_PRE_STRESS`, `SMT_POST_STRESS`, `SETTLE` | `smt.sh` | 30, 30, 60 |
| `PRE_SCAPHANDRE`, `POST_SCAPHANDRE` | `overhead.sh` | 120, 120 |
| `ESSENTIAL_CGROUPS` | `overhead.sh`, `smt.sh`, `validation/general.sh` | `init.scope system.slice user.slice` |
| `VALIDATION_WORKLOAD_CPU`, `VALIDATION_OBSERVER_CPU`, `VALIDATION_MASK` | `validation/general.sh` | `WORKLOAD_CPU`, `TARGET_CPU`, `11` |
| `VALIDATION_PRE_STRESS`, `VALIDATION_OBSERVATION`, `VALIDATION_POLICY_SETTLE` | `validation/general.sh` | 60, 60, 10 |
| `OWNER_USER`, `OWNER_GROUP` | all | — |

## Utility Scripts

| Script | Purpose |
|---|---|
| `extract.sh` | Window SmartWatts CSVs into per-experiment JSONs (`host/`, `rapl/`, `consumer/`) compatible with the shared `plot.py`/`report_*.py` pipeline |
| `cleanup.sh` | Delete `smartwatts/data/` for a clean slate |

## Documentation

| File | Covers |
|---|---|
| `docs/stack.md` | Pipeline architecture, compose/config variants, CSV behaviour, extraction |
| `docs/setup.md` | Setting up SmartWatts on a new host: information gathering, maximal event groups, MSR/RAPL selection, verification |
| `docs/test.md` | Core C-state experiment: flow, timestamps, data layout |
| `docs/formula.md` | Multi-tag runner: archive, curation, metrics |
| `docs/attr.md` | Attribution experiment: low/high/low frequency phases |
| `docs/smt.md` | SMT validation: stressors, cgroup-scope matching, sums |
| `docs/overhead.md` | Overhead measurement: RAPL recorder, cgroup freezing, metrics |
| `docs/validation.md` | End-to-end validation: idle baseline, matching, metrics |

See also `docs/framework.md` in the parent repo for the overall methodology.
