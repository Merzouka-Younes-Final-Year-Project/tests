# SmartWatts Stack

The SmartWatts pipeline turns hardware counters into per-process power
estimates using the PowerAPI toolchain:

```
hwpc-sensor --(writes HWPCReports)--> MongoDB --(reads HWPCReports)--> smartwatts-formula --(writes PowerReports)--> ./data/*.csv
```

- **hwpc-sensor** reads RAPL energy counters and CPU performance counters,
  samples them at `sensor-reports-frequency` Hz, and pushes `HWPCReport`s into
  MongoDB.
- **smartwatts-formula** pulls those reports, maintains per-process power
  models (a base frequency model corrected by per-frequency ratios, and a
  DRAM model), and appends each `PowerReport` as a row to CSV files under
  `./data` — one file per process scope (cgroup hierarchy), e.g.
  `data/sensor-rapl/PowerReport.csv` for the socket-level RAPL reference and
  `data/stress.slice/stress-ng.slice/<scope>/PowerReport.csv` per stressor
  cgroup.

Everything runs on **host networking**: hwpc-sensor requires `--net=host`
for direct access to `/sys` and perf counters, so MongoDB and the formula use
`127.0.0.1` with no service discovery.

## Compose files

| File | Platform | Perf events |
|---|---|---|
| `docker-compose-intel.yaml` | Intel (Comet Lake, i3-10110U) | `CPU_CLK_UNHALTED:REF_P`, `CPU_CLK_UNHALTED:THREAD_P`, `LLC_MISSES`, `INSTRUCTIONS_RETIRED` |
| `docker-compose-amd.yaml` | AMD | `CYCLES_NOT_IN_HALT`, `RETIRED_INSTRUCTIONS`, `RETIRED_UOPS` |

Both define three services:

- `mongo` — `mongo:4.4`, host network, persistent volume `mongo-data`.
- `smartwatts` — `powerapi/smartwatts-formula`, mounts `config_smartwatts.json`
  and binds `./data` to `/data`.
- `hwpc-sensor` — `powerapi/hwpc-sensor`, `privileged: true`, `pid: host`,
  mounts `/sys` and Docker's container metadata, writes samples to MongoDB.

Select the right file for the test machine; the experiment scripts do this
automatically from `$SYSTEM` in `tests/.env`.

## Config files

| File | `sensor-reports-frequency` | Used by |
|---|---|---|
| `config_smartwatts.json` | 1000 Hz | `test.sh`, `formula.sh`, `validation/stable-mean-diff-freq.sh`, `smt.sh`, `overhead.sh`, `validation/general.sh` |
| `config_smartwatts_dvfs.json` | 240000 Hz | DVFS-style runs where phases are short enough that a 1 kHz sample rate cannot span both phases |

Both share the same structure: MongoDB input (`power_reports.hwpc_reports`),
CSV output to `/data`, `cpu-base-freq: 2100`, `cpu-error-threshold: 2.0`,
`disable-dram-formula: true` (no DRAM domain exposed on the Comet Lake client
CPU). `--config-file` is passed to the formula container's command line.

## CSV output and filename behaviour

The formula's CSV destination only takes a `directory` parameter; PowerAPI
names the files itself (one per report/target grouping). There is no way to
pin an exact filename like `energy.json` — after the stack is running, check
`ls data/` for the actual file layout:

```
data/
├── sensor-rapl/PowerReport.csv                    socket RAPL reference
├── stress.slice/stress-ng.slice/<scope>/PowerReport.csv   per-stressor cgroups
└── ...  (one directory per tracked process scope)
```

For a single exactly-named JSON snapshot, the alternative `filedb`
destination (`{"type": "filedb", "filename": "/data/energy.json"}`) supports a
fixed filename but only ever holds the latest report (overwritten each cycle).

## Starting and stopping

```bash
mkdir -p data reporting
chmod 777 data
docker compose -f docker-compose-${SYSTEM}.yaml up -d      # start the pipeline
docker compose -f docker-compose-${SYSTEM}.yaml down       # stop everything (mongo data persists)
docker compose -f docker-compose-${SYSTEM}.yaml logs -f    # watch it work
```

`sudo` may be required because hwpc-sensor runs `--privileged --pid=host`.

## extract.sh

Converts the SmartWatts CSVs into per-experiment JSONs compatible with the
shared `scripts/plot.py` and `scripts/report_*.py` pipeline:

- Reads experiment start timestamps from `./data/timestamps.csv` (written by
  the experiment script in the current working directory).
- Windows each `PowerReport.csv` row into `[start_N, start_N+1)` buckets.
- Writes `./extracted/host/{N}.json` (RAPL package power, field
  `consumption`), `./extracted/rapl/{N}.json` (same values, field `power_w`),
  and `./extracted/consumer/{N}.json` (stressor cgroup power, field
  `consumption`).

Stress cgroup directories accumulate across runs (e.g. `docker-<hash>.scope`),
so all matching `*/stress.slice/stress-ng.slice/*/PowerReport.csv` files are
concatenated before windowing.

## cleanup.sh

Deletes the entire `smartwatts/data/` directory so the next experiment starts
with a clean slate. Call before `docker compose up`.
