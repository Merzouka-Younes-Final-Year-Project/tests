# SmartWatts Formula Configuration

This document describes the SmartWatts formula configuration file (`formula.json`) and the changes that have been introduced since v1. It focuses on the new and relevant configuration parameters.

## How the configuration is loaded

The formula reads a JSON configuration file passed with `--config-file`:

```
python -m smartwatts --config-file /path/to/formula.json
```

In the Docker images the entrypoint already invokes `python -m smartwatts`, so only the flag has to be given (see `docker-compose.yaml` / `docker-compose-csv.yaml`).

Values are resolved with the following priority, highest first:

1. Command-line arguments
2. Environment variables (`POWERAPI_<ARGUMENT_NAME>`)
3. The configuration file

The configuration file has three logical parts:

```json
{
    "verbose": true,
    "stream": false,
    "input": { ... },
    "output": { ... },
    "cpu-base-freq": 2100,
    "...": "..."
}
```

* `verbose` / `stream` — global flags. `stream` enables streaming/real-time mode (it is set to `false` for CSV replay, `true` for MongoDB/socket pipelines).
* `input` — one or more pullers (where the HWPC reports come from).
* `output` — one or more pushers (where the power results go). Typically two: one for `PowerReport` and one for `FormulaReport`.
* The remaining top-level keys — the formula parameters described below.

## Changes since v1

### 1. APERF/MPERF standard deviation threshold

The sample-acceptance gate now works on the standard deviation of the per-CPU **APERF/MPERF ratios** instead of the per-CPU **frequencies in MHz**.

* The parameters were renamed:
  * `cpu-frequency-std-threshold` → `cpu-aperf-mperf-std-threshold`
  * `dram-frequency-std-threshold` → `dram-aperf-mperf-std-threshold`
* The default value changed from `100.0` (MHz) to `0.1` (unitless ratio).
* The gate is now scale-independent: it no longer depends on the CPU base frequency, so the same threshold behaves consistently across different CPUs.

**What it does:** a training sample (and the associated power model usage) is only accepted when the per-CPU APERF/MPERF ratios are close enough to each other, i.e. when the cores run at roughly the same frequency.

**How to set it:** valid values are between `0` and the maximum possible APERF/MPERF ratio of the CPU, which is the maximum turbo frequency divided by the base frequency (typically less than `1`, e.g. `4.1 / 2.1 ≈ 1.95` on a 2.1 GHz CPU with a 4.1 GHz maximum turbo). The default `0.1` accepts samples where the cores run within roughly 10% of each other.

### 2. XGBoost power model and frequency layer step

Two related changes affect the power models:

* The default power model regressor switched from `ElasticNet` (scikit-learn) to `XGBRegressor` (XGBoost). The power model is now decoupled from any specific regressor through an injectable factory, so the underlying model can be swapped without touching the estimation logic.
* A new parameter, `cpu-frequency-layer-step`, controls the **spacing between the frequency layers** (in MHz).

**Frequency layers.** A power model is trained and maintained per frequency layer. The layers are derived from the CPU topology:

* with `cpu-frequency-layer-step` equal to `0` (default), one layer is created for every CPU ratio — with the default `cpu-base-clock` of `100` MHz that is roughly 100 layers, most of which may never be used;
* with a larger step, frequencies are grouped into wider layers and the number of models trained and maintained drops, at the cost of a coarser frequency granularity.

For example, `cpu-frequency-layer-step: 500` creates a layer every 500 MHz (e.g. `100`, `600`, `1100`, ... MHz) instead of every ratio. This option applies to both the CPU and DRAM formulas (they share the same CPU topology).

**Diagnostics.** Because the regressor is no longer hard-coded to scikit-learn, the `FormulaReport` metadata now exposes only what the underlying regressor actually provides (e.g. `feature_importances` for XGBoost) instead of assuming a fixed set of attributes.

### 3. Idle power reported as a separate group

Idle power — the running minimum of the RAPL reference used to separate the *dynamic* power from the total package power — is now reported as its own power report every tick, instead of only being stored in the `FormulaReport` metadata.

* The `PowerReport` for the idle estimate uses the target `idle`. With the CSV pusher this produces a dedicated `sensor-idle/PowerReport.csv` file, alongside `sensor-rapl` and `sensor-global`; with the MongoDB pusher it is stored as a document with `target: "idle"`.
* Power reports for `global` and the containers remain **dynamic-only** (total minus idle). The idle estimate is available on its own in the `idle` group.
* The `idle_power` value is kept in the `FormulaReport` metadata as well, for debugging.

### 4. Per-CPU batched inference

The global and per-target power estimations are now computed per CPU and batched in a single prediction call per frequency layer, reducing the inference overhead. This change does not affect the configuration.

## Configuration reference

### Global flags

| Key | Type | Default | Description |
|---|---|---|---|
| `verbose` | bool | `false` | Enable verbose (debug) logging |
| `stream` | bool | `false` | Enable streaming/real-time mode |

### Input (puller)

| Key | Type | Required | Description |
|---|---|---|---|
| `name` | string | yes | Unique puller name |
| `model` | string | `HWPCReport` | Report model consumed by the puller |
| `type` | string | yes | One of `mongodb`, `csv`, `socket`, `filedb` |

| Type | Extra keys |
|---|---|
| `mongodb` | `uri`, `db`, `collection` |
| `csv` | `files` (comma-separated `rapl.csv,msr.csv,core.csv`) |
| `socket` | `host` (default `127.0.0.1`), `port` (default `9080`) |
| `filedb` | `filename` |

### Output (pusher)

| Key | Type | Required | Description |
|---|---|---|---|
| `name` | string | yes | Unique pusher name |
| `model` | string | `PowerReport` | Report model produced by the pusher (`PowerReport` or `FormulaReport`) |
| `type` | string | yes | One of `csv`, `mongodb`, `influxdb2`, `prometheus`, `opentsdb`, `filedb`, `virtiofs` |

| Type | Extra keys |
|---|---|
| `csv` | `directory`, `tags` (comma-separated metadata keys exported as columns) |
| `mongodb` | `uri`, `db`, `collection` |
| `influxdb2` | `uri`, `org`, `token`, `db`, `port`, `tags` |
| `prometheus` | `uri`, `port`, `metric-name`, `tags` |
| `opentsdb` | `uri`, `port`, `metric-name` |
| `filedb` | `filename` |
| `virtiofs` | `vm_name_regexp`, `root_directory_name` |

With the CSV pusher, each report is written to `{directory}/{sensor}-{target}/{ReportType}.csv`. The `rapl`, `idle` and `global` targets produce `sensor-rapl`, `sensor-idle` and `sensor-global`; each container target produces `sensor-{container}`; the `FormulaReport` is written under the formula hash.

### Formula parameters

| Key | Type | Default | Description |
|---|---|---|---|
| `disable-cpu-formula` | bool | `false` | Disable the CPU formula |
| `disable-dram-formula` | bool | `false` | Disable the DRAM formula |
| `cpu-rapl-ref-event` | string | `RAPL_ENERGY_PKG` | RAPL event used as the CPU power reference |
| `dram-rapl-ref-event` | string | `RAPL_ENERGY_DRAM` | RAPL event used as the DRAM power reference |
| `cpu-tdp` | int | `400` | CPU TDP in Watt |
| `cpu-base-clock` | int | `100` | CPU base clock in MHz |
| `cpu-base-freq` | int | `2100` | CPU base frequency in MHz |
| `cpu-frequency-layer-step` | int | `0` | Spacing between the frequency layers in MHz; `0` creates a layer for every CPU ratio |
| `cpu-error-threshold` | float | `2.0` | Error threshold for the CPU power models in Watt |
| `dram-error-threshold` | float | `2.0` | Error threshold for the DRAM power models in Watt |
| `cpu-aperf-mperf-std-threshold` | float | `0.1` | Maximum standard deviation of the per-CPU APERF/MPERF ratios accepted to train and use a CPU power model |
| `dram-aperf-mperf-std-threshold` | float | `0.1` | Maximum standard deviation of the per-CPU APERF/MPERF ratios accepted to train and use a DRAM power model |
| `sensor-reports-frequency` | int | `1000` | Measurement frequency in milliseconds (must match the sensor) |
| `learn-min-samples-required` | int | `10` | Minimum number of samples before a power model is learned |
| `learn-history-window-size` | int | `60` | Size of the history window used to keep training samples |
| `learn-error-window-size` | int | `60` | Size of the error window used to trigger the learning of a new power model |
| `learn-error-window-method` | string | `median` | Method used to compute the error window (`median` or `mean`) |

### CPU topology and frequency layers

The frequency layers are computed from `cpu-base-clock`, `cpu-base-freq` and `cpu-frequency-layer-step`:

* base ratio = `cpu-base-freq / cpu-base-clock`
* supported frequencies = `range(cpu-base-clock, cpu-base-clock * 100 + 1, cpu-frequency-layer-step)` when the step is positive, otherwise every ratio (`cpu-base-clock` steps)
* each tick, a CPU is assigned to the nearest supported frequency layer lower than or equal to its current frequency

With the default values (`cpu-base-clock` 100, `cpu-base-freq` 2100) and `cpu-frequency-layer-step` 0, this produces 100 layers of 100 MHz each.

## Examples

### CSV replay (capture/replay pipeline)

```json
{
    "verbose": true,
    "stream": false,
    "input": {
        "puller_csv": {
            "model": "HWPCReport",
            "type": "csv",
            "name": "puller_csv",
            "files": "/data/input/rapl.csv,/data/input/msr.csv,/data/input/core.csv"
        }
    },
    "output": {
        "pusher_csv": {
            "model": "PowerReport",
            "type": "csv",
            "name": "pusher_csv",
            "directory": "/data/output"
        },
        "pusher_csv_formula": {
            "model": "FormulaReport",
            "type": "csv",
            "name": "pusher_csv_formula",
            "directory": "/data/output"
        }
    },
    "cpu-base-freq": 2100,
    "cpu-frequency-layer-step": 500,
    "cpu-error-threshold": 2.0,
    "cpu-aperf-mperf-std-threshold": 0.1,
    "disable-dram-formula": true,
    "sensor-reports-frequency": 1000
}
```

### MongoDB streaming

```json
{
    "verbose": true,
    "stream": true,
    "input": {
        "puller_mongodb": {
            "model": "HWPCReport",
            "type": "mongodb",
            "name": "puller_mongodb",
            "uri": "mongodb://mongodb:27017",
            "db": "db_sensor",
            "collection": "prep"
        }
    },
    "output": {
        "pusher_mongodb": {
            "model": "PowerReport",
            "type": "mongodb",
            "name": "pusher_mongodb",
            "uri": "mongodb://mongodb:27017",
            "db": "db_power",
            "collection": "power"
        },
        "pusher_mongodb_formula": {
            "model": "FormulaReport",
            "type": "mongodb",
            "name": "pusher_mongodb_formula",
            "uri": "mongodb://mongodb:27017",
            "db": "db_power",
            "collection": "formula"
        }
    },
    "cpu-base-freq": 2100,
    "cpu-error-threshold": 2.0,
    "cpu-aperf-mperf-std-threshold": 0.1,
    "disable-dram-formula": true,
    "sensor-reports-frequency": 1000
}
```
