# Issues: SmartWatts validation scripts

This document records the issues encountered with the validation scripts
(`validation/general.sh`, `validation/per-core-freq-error.sh`, the shared
`common.sh` helpers, and their support scripts) and how each was addressed.
Full conversation: `session.md` in this directory.

Background context: `task.md` originally reported that the `xgboost` image
produced no measurement for the stressor even though models were trained, and
asked to validate the test setup before investigating the tool. The issues
below were found while doing exactly that validation.

---

## Issue 1 — Sensor path mismatch (`./data` vs `$DATA_DIR`)

### Symptom

- `general.sh` `collect` produced empty results: all 5 `validation/*.json`
  were `[]` → "no valid records" for every experiment.
- `general.sh` and `per-core-freq-error.sh` wrote `timestamps.csv`,
  `phases.csv` and `run_metadata.env` into the shared staging dir
  `./data` (i.e. `tests/data` after `cd "$TOP_DIR"`), which the sensor never
  writes to.
- `per-core-freq-error.sh` printed `ERROR: sensor did not produce rapl.csv
  within 60s. Aborting.`
- A stale per-core `phases.csv` (8 experiment scopes) appeared in general's
  data dir — leaked via `cp -r ./data/. "$DATA_DIR/"`.

### Root cause

`chaos.sh` is the correct implementation: it operates on `$DATA_DIR/sensor-csv`
(the directory the compose file actually mounts as the sensor's `/data`, e.g.
`.../validation/general/experiment/amd/data/sensor-csv`). `general.sh` and
`per-core-freq-error.sh` instead used `./data/sensor-csv` in `_init_dirs`,
`_wait_for_sensor_csv` and cleanup, so:

- the sensor never wrote to the path the script was watching (`$DATA_DIR` is
  where the CSV sensor actually lands), and
- experiments ran with no overlapping sensor data, producing empty results.

### Fix applied

Full migration to `$DATA_DIR` in `general.sh` and `per-core-freq-error.sh`,
mirroring `chaos.sh`:

- `_init_dirs` now creates/cleans `$DATA_DIR/sensor-csv`.
- `_wait_for_sensor_csv` waits on `$DATA_DIR/sensor-csv/rapl.csv`.
- `timestamps.csv` / `phases.csv` / `run_metadata.env` are written directly
  under `$DATA_DIR`.
- The `./data` staging + `cp -r ./data/. "$DATA_DIR/"` were dropped, which
  eliminates the stale-file contamination.

---

## Issue 2 — Sensor produces too little data / stale re-run dir (O_EXCL)

### Symptom

- The `general` run's sensor data (`rapl.csv`, 11:49:10 → 11:52:48 local) did
  **not overlap** the experiments (11:58:30 → 12:14:21): the sensor produced
  only ~219 s of data and stopped well before the experiments started.
- `per-core-freq-error.sh` data showed experiments 1–4 with records but 5–8
  empty — the sensor appeared to die mid-run.

### Root cause

`_init_dirs` never cleaned `$DATA_DIR/sensor-csv`. Because the CSV sensor opens
its output files with `O_EXCL`, on a **re-run** it exited immediately (crash
loop) when stale CSV files were still present → a dead sensor during capture.
A leftover sensor container from a previous run could also survive `up -d`
(which is idempotent and does not restart an already-running container).

### Fix applied

- `_init_dirs` now does `rm -f "$DATA_DIR/sensor-csv"/*.csv` before capture.
- `_start_smartwatts` runs `docker compose -f "$compose" down` before
  `up -d`, so a stale/crashed sensor container is always recreated fresh.

**Residual risk (not fixed in code):** whether the sensor also dies *mid-run*
for a first, clean run is an environmental/live-diagnosis question on this AMD
host. Verification step: after the fixes, run a short `collect 1` and confirm
`sensor-csv` covers the whole experiment window; if it still dies, inspect
`docker logs sw-general-sensor-csv` at the point of death.

---

## Issue 3 — `metrics.py` crashes on missing PowerReport

### Symptom

`per-core-freq-error/metrics.py` crashed when computing metrics for a phase
whose scope had no PowerReport.

### Root cause

`phase_power_file` returns `None` when no PowerReport is found for a phase
scope; `load_power(None)` then called `os.path.isfile(None)` → `TypeError`
(metrics.py:32-39).

### Fix applied

Added a `None` guard at the top of `load_power`:

```python
if not path:
    return None
```

A missing PowerReport now yields `n/a` instead of crashing.

---

## Issue 4 — Inference container name conflict on re-run

### Symptom

The inference step failed to start a formula container for a tag when a
container from a previous run still existed.

### Root cause

`_infer_containers_start` in `common.sh` ran
`docker run -d --name "sw-infer-${tag}" ...` without first removing a leftover
container, so Docker failed with a name conflict.

### Fix applied

`common.sh` `_infer_containers_start` now removes any existing container
before starting a fresh one:

```bash
docker rm -f "sw-infer-${tag}" 2>/dev/null || true
```

---

## Issue 5 — Formula replay stall (~60% of input, per-core)

### Symptom

In the per-core run the formula replay stopped producing new `rapl` output for
360 s, stalling at ~60% of the input window (newest output ≈ exp5 phase 1,
input end ≈ exp8). The stall detector correctly aborted the replay.

### Root cause / status

Not a provable test-setup bug. The formula container stopped making progress
even though input data existed further out — consistent with a frozen/too-slow
formula container (resource contention right after a long collection on a
loaded machine), not an input gap. This is noted as an observation to re-verify
after the code fixes above; no code change was applied for it.

---

## Issue 6 — Duplicate per-image formula configs

### Symptom

Multiple inference images (`xgboost`, `v1`, `per_cpu_inference`, `idle`)
each had their own per-tag config files, but several of them introduced no
distinct change.

### Root cause

Comparing the configs (after normalizing the host-dependent `cpu-base-freq`):

- `per_cpu_inference` and `idle` were **byte-identical** — both add only
  `"cpu-aperf-mperf-std-threshold": 0.1`.
- `v1` uses the base `config_smartwatts_csv{,_amd}.json` (no new keys).
- `xgboost` is the only one adding `"cpu-frequency-layer-step": 500`
  (on top of the threshold).
- `cpu-base-freq` genuinely differs per host (2100 default vs 3600 for the AMD
  box), so host variants could not be dropped.

### Fix applied

Consolidated the duplicate configs into a single shared config per scenario:

- Created `config_smartwatts_csv_new{,_amd}.json` in each scenario
  (`general`, `per-core-freq-error`, `chaos`) from the per_cpu_inference
  originals.
- Deleted the `idle` and `per_cpu_inference` config files → **8 → 6 configs
  per scenario** (24 → 18 total).
- `common.sh` `_config_config_basename()` (added at common.sh:654) maps the
  tags to a config basename:
  - `idle`, `per_cpu_inference` → `new`
  - `xgboost` → `xgboost`
  - anything else → base config
- `_config_for_tag` resolves through that basename, preserving the existing
  precedence (`<basename>_<system>` → `<basename>` → `<system>` → base).

---

## Issue 7 — xgboost image attributes ~0 W to the stressor (tool, not setup)

### Symptom

- xgboost produced no measurement for the stressor docker scopes
  (`/stress.slice/stress-ng.slice/docker-*.scope`): every PowerReport is 0.0 W
  (e.g. docker-cf5ac…: 1 row, power 0.0), and the `stress-ng.slice` aggregate is
  all-zero. `sensor-global` has inference entries but is near-zero (p50 ≈ 1.2 W
  vs v1's ≈ 20.8 W).
- v1, run against the same input, attributes real power to those scopes
  (10–24 W, 36–66 rows each).

### Test-setup validation (this is correct)

- Input CSVs complete: core.csv/msr.csv/rapl.csv span all 30 experiments
  (1786478974199 → 1786484739199); 30 docker stressor scopes present with
  23,557 rows having CYCLES>0.
- Config resolution correct: xgboost → `config_smartwatts_csv_xgboost_amd.json`
  (cpu-base-freq 3600 — correct for the Ryzen 3 3100, base 3.6 GHz;
  aperf/mperf-threshold 0.1; frequency-layer-step 500).
- Replay pipeline identical for all images (same mounts/input; only per-tag
  config differs). xgboost's replay did run and produced output for
  rapl/idle/global and system.slice targets.

### Root cause (confirmed — formula training-bootstrap bug, not setup/config)

The 0 W attribution affects **all three "new"-formula images** (`xgboost`,
`per_cpu_inference`, `idle`) — not just `xgboost` — and is a **code bug in the
SmartWatts 2.4.1 formula**, not a test-setup or config problem. Proven
empirically and by source inspection (formula source extracted from both
images; diff + analysis below):

- Empirically: running the xgboost image with the config threshold set to
  0.4, to 100.0, and with the key **removed entirely** all still produce
  `sensor-global = 0.0`; the **same base config** run on the `v1` image
  attributes real power (stressor ~23 W). Both images report
  "SmartWatts 2.4.1 / PowerAPI 2.10.0" but ship different formula code.
- Source (`handler/hwpc_report.py`): the new formula retrains a power model
  only when its accumulated prediction error exceeds `cpu-error-threshold`
  (`error_history.compute_error() > error_threshold`, default 2.0 W), but while
  a layer is **unfitted** the stored error is forced to 0.0 (the
  `PowerModelNotInitializedException` path and the `predict(...) or dynamic_ref`
  fallback both yield 0). With all-zero error history, the `0.0 > 2.0` gate
  never opens, so `update_power_model()` is never called, so no layer is ever
  fitted, and `_batch_predict_power(..., skip_unfitted=True)` returns 0 for all
  dynamic attribution forever (bootstrap deadlock).
- The `v1` image's code force-fits the model on the first tick
  (`except NotFittedError: store_sample_in_history(rapl_power);
  update_power_model(0.0, tdp)`) — this bootstrap path was removed in the new
  code. `sensor-idle` (idle power estimator) is computed correctly
  (~20.1 W) in the new images; only the dynamic/model attribution is broken.
- The `cpu-aperf-mperf-std-threshold` value (0.1 → 0.4) is therefore a no-op
  for the 0 W symptom; the configs were still updated to 0.4 and left in
  place (harmless, matches the re-collect intent).

### Resolution

Validation proceeds using the **`v1` image only** (it fits its model correctly).
The new-formula images (`xgboost`, `per_cpu_inference`, `idle`) are excluded
from the validation results until the formula bootstrap bug is fixed upstream;
their inference outputs were removed. Secondary note: both xgboost and v1
replays stalled early (Issue 5); this does not explain the zero attribution,
which is visible within the covered overlap (experiments 1–6).

---

## Files touched

- `../common.sh` — `_infer_containers_start` (`docker rm -f`), `_config_config_basename`, `_config_for_tag`
- `validation/general.sh` — `$DATA_DIR` migration, sensor-csv cleanup, `down` before `up -d`
- `validation/per-core-freq-error.sh` — same migration
- `validation/per-core-freq-error/metrics.py` — `load_power(None)` guard
- `validation/{general,per-core-freq-error,chaos}/config_smartwatts_csv{,_amd,_new,_new_amd,_xgboost,_xgboost_amd}.json` — consolidated config set
