# chaos.sh — SmartWatts chaos experiment spec

## Goal

A `validation/chaos.sh` script, similar in spirit to `./validation/general.sh` and
`./formula.sh` (phase-based runner sourcing `$TOP_DIR/common.sh` and the global
`.env`), that runs a seeded-random multi-phase experiment on a set of CPUs.
Per phase, each CPU is randomly assigned a state drawn from four axes of
variability: workload / no workload, C-states enabled / disabled, frequency,
and turbo boost. Injected `[all-idle, single-busy]` validation phases every K
chaos phases provide clean windows for post-hoc model-error validation.

`chaos.sh` is **data collection only** (sensor → local CSV). Formula inference
is not possible live: the stock `powerapi/smartwatts-formula` CSV puller is
non-streaming (`config_validator.py`: csv input requires `stream: false` and
all input files to exist at startup), so inference is inherently
capture-then-replay. A separate post-hoc script (`extract-error.sh`) replays
the formula on saved data and computes error metrics.

## File layout

```
smartwatts/validation/
├── chaos.sh                          # runner
└── chaos/
    ├── gen_plan.py                   # seeded phase-plan generator
    ├── docker-compose-intel.yaml     # sensor (CSV) + formula (profile: replay)
    ├── config_smartwatts_csv.json    # formula csv-in / csv-out config
    ├── extract-error.sh              # post-hoc: replay (opt) + error metrics
    ├── extract_error.py              # window join + metrics
    └── data/                         # created at runtime
        ├── sensor-csv/               #   rapl.csv, msr.csv, core.csv
        ├── formula-output/           #   PowerReport.csv + FormulaReport.csv (replay)
        ├── manifest.csv              #   per-(phase,cpu) configuration list
        ├── timestamps.csv            #   phase boundaries
        └── run_metadata.env          #   SEED, system state, freq list
```

AMD compose file (`docker-compose-amd.yaml`) is deferred: the user adds it on
that host. `chaos.sh` just picks `docker-compose-${SYSTEM}.yaml` from
`validation/chaos/`.

## Environment variables

Sourced from the global `$TOP_DIR/.env` (like all existing scripts) and added
to both `.env` and `.env.example`, scoped `SMARTWATTS_VALIDATION_CHAOS_*`:

| Variable | Required | Default | Meaning |
|---|---|---|---|
| `SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS` | yes | – | CPUs chaos may manipulate + pin stress-ng workers to. Format `1,2-4,5,6`. **Must not contain 0** (orchestrator stays pinned to CPU 0); all listed CPUs must be online. |
| `SMARTWATTS_VALIDATION_CHAOS_PHASE_LEN` | no | 30 | Phase duration in seconds. |
| `SMARTWATTS_VALIDATION_CHAOS_VALIDATION_INTERVAL` | no | 3 | Inject `[all-idle, single-busy]` after every K chaos phases. |
| `SMARTWATTS_VALIDATION_CHAOS_FORMULA_IMAGE` | no | `powerapi/smartwatts-formula` | Image used for replay; point at a locally-built SmartWatts variant when testing modifications. |
| `SMARTWATTS_VALIDATION_CHAOS_SEED` | no | script-level constant | See below. |

`SEED` is defined at the script level (a constant in `chaos.sh`'s header, e.g.
`CHAOS_SEED=42`), overridable via `SMARTWATTS_VALIDATION_CHAOS_SEED`. It is the
single value passed to Python `random` and guarantees reproducibility. Since
the possible states (available frequencies, CPU list) change per host,
repeatability is per host; the frequency list is therefore recorded in
`run_metadata.env`.

## CLI

- `./chaos.sh <total_seconds>` — run the experiment.
- `./chaos.sh --dry-run <total_seconds>` — print the phase plan generated from
  the seed without touching the host.

Phase count = `floor(total_seconds / PHASE_LEN)`; any remainder seconds are
added to the last phase. Validation phases are counted normally within the
total length (no subtraction).

## CPU state model

Four states per CPU, per phase:

| State | Worker | C-states | Governor / frequency | Turbo |
|---|---|---|---|---|
| `idle` | none | enabled | userspace, min available step | – |
| `busy_fixed_cstates_off` | stress-ng prime | disabled (`cpupower idle-set -D 0`) | userspace, random available step | – |
| `busy_fixed_cstates_on` | stress-ng prime | enabled | userspace, random available step | – |
| `turbo` | stress-ng prime | random enabled/disabled | ondemand, full range (min–max) | enabled (global) |

- Available frequencies are read once at startup from
  `cpupower frequency-info` ("available frequency steps").
- Each busy CPU picks its frequency **independently and uniformly** from the
  full available list — different busy CPUs can be at different frequencies in
  the same phase.
- Turbo is global hardware state: enabled iff at least one CPU is in the
  `turbo` state this phase (`_enable_turbo_boost` / `_disable_turbo_boost` from
  `common.sh`), recorded per phase.
- Idle CPUs get freq = min step (deterministic governor state).

## Phase plan generation (`gen_plan.py`)

Seeded with `SEED`; inputs: phase count, CPU list, available frequencies,
validation interval K. Output: JSON plan consumed by `chaos.sh`.

- Pattern: repeat the block `[chaos × K, validation_idle, validation_busy]`,
  truncated to the phase budget. A validation pair is only emitted if both
  slots fit; leftover slots become chaos phases.
- `validation_idle`: all `AVAILABLE_CPUS` idle.
- `validation_busy`: one randomly chosen CPU, random fixed frequency, random
  C-states. Never the `turbo` state (fixed-freq only).
- Chaos phases: each CPU independently uniform over the 4 states.

These injected phases exist so the post-hoc script can compute model error
(idle baseline window → single-workload window), mirroring the before/after
pattern of `validation/general.sh`.

## Execution loop (`chaos.sh`)

Per phase, contiguous, **no overlap — the phase-end timestamp is only recorded
after the phase's stress-ng runners have exited** (applied at every phase
boundary, chaotic or validation):

1. For each CPU busy this phase, launch its worker from orchestrator CPU 0:
   `taskset -c 0 ./stress-ng -c 1 -t $((PHASE_LEN + 5))s --taskset <cpu> --cpu-method prime -q &`
   and record the PID.
2. Record `start_ts`; apply per-CPU C-states and frequency/governor
   (`cpupower -c <cpu> frequency-set …`, `idle-set …`); then toggle global
   turbo.
3. `sleep PHASE_LEN`.
4. At the boundary, `wait` on all workers launched this phase — they
   self-terminate within the +5 s margin; **never kill** (replicates
   `validation/stable-mean-diff-freq.sh`).
5. Record `end_ts` (after the wait → idle phases are clean), append
   `manifest.csv` + `timestamps.csv` rows.
6. Next phase repeats from step 1.

Run lifecycle (mirrors `general.sh` / `stable-mean-diff-freq.sh`):

- `sudo -v`, `_archive_all_existing "$SCENARIO_DIR"`, `_check_governor`,
  `_reduce_noise`, cgroup freeze.
- `mkdir -p data/sensor-csv data/formula-output` + `chmod 777` **before**
  `docker compose up` so docker never recreates them (existing permission
  setup must be preserved). `rm -f data/sensor-csv/*.csv` (sensor refuses to
  overwrite existing CSVs, O_EXCL).
- Runtime feasibility check (per `docs/issues.md`): `perf stat -e '{…6 events…}' -a -- sleep 2`
  must count with sane `time_running`; abort otherwise.
- `docker compose -f "$SCENARIO_DIR/docker-compose-${SYSTEM}.yaml" up -d`
  (sensor only — formula is under `profiles: ["replay"]`); wait for the sensor
  CSVs to appear + ~20 s init.
- Run phases; `docker compose down`; thaw + `_restore_noise` (trap-guarded).
- Copy `config_smartwatts_csv.json` into `data/` for replay.

## Outputs

- `data/sensor-csv/{rapl,msr,core}.csv` — hwpc-sensor raw reports.
- `data/manifest.csv` — the full configuration list for later scripts:
  `phase_idx, phase_type, cpu, state, cstates, freq_mhz, governor, turbo_global, start_ts, end_ts`.
- `data/timestamps.csv` — `phase_idx, phase_type, start, end`.
- `data/run_metadata.env` — `SEED`, `SYSTEM`, `AVAILABLE_CPUS`, available
  frequency list, HW min/max MHz, timings.

## Compose stack (`validation/chaos/docker-compose-intel.yaml`)

- **sensor**: hwpc-sensor with `-r csv -U /data -f 1000`; rapl
  `RAPL_ENERGY_PKG`; msr `TSC`, `APERF`, `MPERF`; core group with the maximum
  number of events that still schedules with the NMI watchdog occupying one GP
  counter — **6 events = 3 GP + 3 fixed** (issues.md option 2):
  `UNHALTED_REFERENCE_CYCLES` (fixed), `CPU_CLK_UNHALTED:THREAD_P` (fixed),
  `INSTRUCTIONS_RETIRED` (fixed), `LLC_MISSES` (GP), `UOPS_RETIRED:ALL` (GP),
  `L2_RQSTS:MISS` (GP). Volume: `./data/sensor-csv`.
- **formula** (profile `replay`): `$SMARTWATTS_VALIDATION_CHAOS_FORMULA_IMAGE`,
  `config_smartwatts_csv.json` mounted, `./data/sensor-csv` →
  `/data/input:ro`, `./data/formula-output` → `/data/output`. Modeled on the
  smartwatts repo's `docker-compose-csv.yaml` + `smartwatts-csv-csv.json`.
  Non-streaming csv puller: runs once on the captured files, then exits.

## Post-hoc error validation (`extract-error.sh` + `extract_error.py`)

Runs later on already-saved data (not part of the live measurement):

- Usage: `extract-error.sh <run-dir> [--output-folder <dir>] [--replay]`
- `--replay`: run the formula container against `run-dir/data/sensor-csv` →
  `run-dir/data/formula-output`.
- `--output-folder`: override where `formula-output/` is read from, so error
  can be computed for different SmartWatts versions against the same recorded
  run (needed for the user's proposed SmartWatts solution).
- Inputs: `manifest.csv` + `timestamps.csv` + `sensor-csv/rapl.csv` (RAPL
  reference, hence the run-dir is required) + formula-output PowerReports.
- For each `validation_busy` phase: RAPL baseline = mean over the preceding
  `validation_idle` phase; workload window = the busy phase (full window, no
  trimming). Join per-consumer attribution as in `general.sh`'s
  `_extract_validation_consumers` and report **attribution ratio, relative
  error / MAPE, WAPE** (reusing `$TOP_DIR/scripts` helpers and
  `robust_mean` from `stats_utils`) into `run-dir/results/…/metrics` plus
  per-window JSONs and plots.

## Notes / deferred

- `cpu-base-freq` in `config_smartwatts_csv.json` is host-specific (2100 for
  the i3-10110U) — adjust per `SYSTEM`.
- First replay run verifies that the stock formula image's csv puller works;
  otherwise use the user's locally-built image via
  `SMARTWATTS_VALIDATION_CHAOS_FORMULA_IMAGE`.

---

## Proposed implementation steps

1. **Env plumbing**: add the `SMARTWATTS_VALIDATION_CHAOS_*` variables to
   `tests/.env` and `tests/.env.example`; add a `_load_env` + `AVAILABLE_CPUS`
   parser (rejecting `0`, validating online CPUs) in `chaos.sh`.
2. **`gen_plan.py`**: seeded plan generator (state model, validation
   injection, JSON output); test determinism with `--dry-run`.
3. **`chaos.sh` skeleton**: CLI (`<total_seconds>`, `--dry-run`), run
   lifecycle (archive, noise reduction, dirs/permissions, compose up/down,
   restore via trap), phase loop with delayed boundary timestamping.
4. **Workload management**: per-phase stress-ng workers with `-t` timeout,
   `wait`-only reaping, `_record_stressor_pid`-style PID tracking.
5. **CPU control helpers**: per-CPU C-states (`idle-set`), frequency/governor
   (`frequency-set`), global turbo toggling; read the available-frequency list
   at startup.
6. **Compose + config**: `docker-compose-intel.yaml` (sensor with 6-event core
   group + formula under `replay` profile) and `config_smartwatts_csv.json` in
   `validation/chaos/`; perf-stat feasibility check before sensor start.
7. **Manifest/timestamps/metadata outputs** wired into the phase loop.
8. **`extract-error.sh` + `extract_error.py`**: replay flag, window extraction
   from manifest, RAPL baseline + consumer join, metrics (ratio/MAPE/WAPE)
   and plots, `--output-folder` support.
9. **Verification**: `bash -n`; `--dry-run` determinism; short live run
   (~90 s) checking manifest/timestamps/CSVs; replay + metrics on the short
   run; stock-image csv-puller check.
