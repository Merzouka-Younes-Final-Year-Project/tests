# system.md — Integrating a new system (server) into the chaos pipeline

This document describes, in a host-agnostic way, the steps to onboard a new
server into the SmartWatts chaos experiment (`validation/chaos.sh`). It is a
procedure with a worked example: the Intel i3-10110U host (SYSTEM id `intel`),
which is the only onboarded system so far.

Most of the pipeline is shared and host-independent:

- `validation/chaos.sh` — the runner (seeded-random multi-phase experiment)
- `validation/chaos/gen_plan.py` — phase-plan generator
- `validation/chaos/extract-error.sh` + `extract_error.py` — post-hoc replay
  and error metrics
- `validation/chaos/data/` — output (sensor-csv, formula-output, manifest,
  timestamps, metadata)

What is per-host:

| Artifact | Purpose |
|---|---|
| `validation/chaos/docker-compose-${SYSTEM}.yaml` | hwpc-sensor command (events, CSV output) + formula replay service |
| `validation/chaos/config_smartwatts_csv.json` | formula config, `cpu-base-freq` is host-specific |
| `CHAOS_CORE_EVENTS` in `validation/chaos.sh` | core event group (must match the compose file) |
| `.env` | `SYSTEM`, `SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS`, plus `WORKLOAD_CPU`, `IDLE_CPUS`, `IRQ_CPU`, `FREQUENCY` consumed by `common.sh` helpers |

---

## 1. Host prerequisites

The host must satisfy the checks performed by `chaos.sh` and its helpers:

- **userspace governor** available on the CPU frequency driver
  (`_check_governor` aborts otherwise). On Intel this usually requires
  `intel_pstate=disable` on the kernel command line (acpi-cpufreq exposes the
  userspace governor); on AMD the acpi-cpufreq driver provides it.
  Check: `cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors`
- **cpupower** installed and functional (`cpupower frequency-info` must list
  the available frequency steps — this is the chaos frequency pool).
- **perf** available for the event-group feasibility check
  (`sudo perf stat -e '{...}' -a -- sleep 2`).
- **docker** with the stress-ng image used by the `./stress-ng` wrapper
  (`ghcr.io/colinianking/stress-ng`).
- **sudo** rights for the user running the scripts.
- Recommended (noise hygiene, see `smartwatts/docs/issues.md`):
  `isolcpus=<cpus> nohz_full=<cpus> rcu_nocbs=<cpus>` on the kernel command
  line (`_check_isolcpus`), and suspend/hibernate masked so the PMU cannot be
  corrupted by a resume cycle.

## 2. Host introspection

Run the following on the new server and record the values (they are the
inputs to the per-host configuration):

| Command | What it feeds |
|---|---|
| `lscpu` | SMT topology → how to pick `AVAILABLE_CPUS` (see §5) |
| `cat /proc/sys/kernel/nmi_watchdog` | 0/1 → GP counter budget (§3) |
| `cpupower frequency-info` | available frequency steps (chaos freq pool), base frequency (→ `cpu-base-freq`), boost support |
| `cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors` | userspace governor present (§1) |
| hwpc-sensor startup log (`pmu: found ... having N counters`) | GP/fixed counter counts and RAPL domains |

Caveat from `docs/issues.md`: the hwpc-sensor log line reports the *static*
libpfm model table, which can overstate the counters your CPU actually
exposes. The `perf stat` empirical test (§3) is the ground truth.

## 3. Event-budget worksheet (max core event group)

The core event group must be the **maximum number of events that still
schedules** as a single perf group. Rules (detailed in `docs/issues.md`):

1. Perf opens the core events as one group; it only schedules if **every**
   event gets a hardware counter at the same time. If not, the group is never
   scheduled (`time_running ≈ 0`) — silently, when the NMI watchdog is on.
2. Per logical CPU: **GP counters** (any event) + **fixed counters** (free,
   but only for their specific events).
3. The NMI watchdog permanently occupies **1 GP counter** when
   `/proc/sys/kernel/nmi_watchdog` = 1.
4. Budget check:
   ```
   GP demand  = (GP-only events) + (1 if nmi_watchdog enabled)
   GP budget  = GP counters per logical CPU (minus watchdog)
   Fixed demand = fixed-twin events
   The group fits iff GP demand ≤ GP budget and fixed demand ≤ fixed counters.
   ```
5. **Empirical verification (decisive):**
   ```bash
   sudo perf stat -e '{event1,event2,...}' -a -- sleep 2
   ```
   - all events count, `time_enabled == time_running` → fits, no multiplexing;
   - counts but `time_enabled > time_running` → fits, multiplexed (normal when
     many cgroups are monitored);
   - `time_running ≈ 0` / `<not counted>` → the group never schedules; reduce
     events or free a counter.

### Worked example — Intel i3-10110U (Comet Lake, 2C/4T), SYSTEM=`intel`

Per logical CPU: **4 GP + 3 fixed** counters. NMI watchdog on → **3 GP free**.

Chosen set (6 events = 3 GP + 3 fixed, `docs/issues.md` option 2):

| Event | Counter |
|---|---|
| `UNHALTED_REFERENCE_CYCLES` | fixed 2 |
| `CPU_CLK_THREAD_UNHALTED:THREAD_P` | fixed 1 |
| `INSTRUCTIONS_RETIRED` | fixed 0 |
| `LLC_MISSES` | GP |
| `UOPS_RETIRED:ALL` | GP |
| `L2_RQSTS:MISS` | GP |

The same set must appear in **two places**, kept in sync:
- `command:` of the `sensor-csv` service in
  `validation/chaos/docker-compose-${SYSTEM}.yaml`;
- `CHAOS_CORE_EVENTS` constant in `validation/chaos.sh` (used by the
  pre-run `perf stat` feasibility check, which aborts the run if the group
  does not schedule).

### Other vendors

- **AMD hosts** have no fixed counters: budget = GP counters per logical CPU
  − 1 (watchdog). Build the group from GP-only events that fit; the
  `docs/issues.md` empirical test decides. Existing AMD deployments use
  events such as `CYCLES_NOT_IN_HALT`, `RETIRED_INSTRUCTIONS`,
  `RETIRED_UOPS`.
- Any CPU where the available events differ: apply the same worksheet.

## 4. Per-host formula config

`validation/chaos/config_smartwatts_csv.json` is the csv-in/csv-out formula
config (non-streaming csv puller on
`/data/input/{rapl,msr,core}.csv`, PowerReport + FormulaReport pushers to
`/data/output`). Host-specific fields:

- **`cpu-base-freq`** — the CPU's base frequency in MHz. On the Intel host:
  `2100` (i3-10110U). Read the base frequency from `cpupower frequency-info`
  or the CPU spec; a wrong value biases the formula's power model.
- **`disable-dram-formula`** — keep `true` on hosts where RAPL does not
  expose a DRAM domain (client Intel CPUs); on servers that expose
  `RAPL_ENERGY_DRAM` you may want it `false` (adjust the sensor's rapl group
  accordingly).

The config is copied into the run's data directory by `chaos.sh`
(`data/config_smartwatts_csv.json`) so that later replay can use it.

## 5. `.env` configuration

In `tests/.env` (see also `.env.example`):

- `SYSTEM=<id>` — hardware identifier; `chaos.sh` loads
  `validation/chaos/docker-compose-${SYSTEM}.yaml`.
- `SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS=<list>` — CPUs chaos may
  manipulate and pin stress-ng workers to (format `1,2-4,5,6`).
  **Must not contain CPU 0** (the orchestrator stays pinned to 0); all listed
  CPUs must be online. Pick based on the host topology (e.g. one thread per
  physical core, excluding the CPUs used for housekeeping/IRQ handling).
- `SMARTWATTS_VALIDATION_CHAOS_PHASE_LEN` / `..._VALIDATION_INTERVAL` /
  `..._FORMULA_IMAGE` / `..._SEED` — optional, defaults in `chaos.sh`.
- `WORKLOAD_CPU`, `IDLE_CPUS`, `IRQ_CPU`, `FREQUENCY` — used by `common.sh`
  helpers (`_reduce_noise` locks `WORKLOAD_CPU` at `FREQUENCY`, pins IRQs to
  `IRQ_CPU`, etc.); set them consistently with the new host.

## 6. Onboarding validation checklist

On the new server, in order:

1. **Event group feasibility** — run the `perf stat` test from §3 with the
   chosen core events; the group must count (chaos.sh re-checks this before
   every run and aborts otherwise).
2. **Dry run** — `./smartwatts/validation/chaos.sh --dry-run <total>`:
   prints the available frequency pool and the seeded phase plan (including
   the injected validation phases). No host state is touched.
3. **Short live run** — `./smartwatts/validation/chaos.sh 90` (or
   `--dry-run` value); verify afterwards:
   - `data/sensor-csv/{rapl,msr,core}.csv` exist and are non-empty;
   - `data/manifest.csv` has one row per (phase, CPU) with sane timestamps;
   - `data/timestamps.csv` phase boundaries look right (end ≈ start +
     phase_len + worker margin);
   - `data/run_metadata.env` records the seed, CPU list and frequency pool.
4. **Replay + metrics** —
   `./smartwatts/validation/chaos/extract-error.sh <run-dir> --replay`:
   the formula produces `formula-output/` PowerReports from the captured CSVs,
   and the validation windows yield attribution ratio / relative error / WAPE
   plus a plot. If the stock `powerapi/smartwatts-formula` image cannot read
   the CSVs, set `SMARTWATTS_VALIDATION_CHAOS_FORMULA_IMAGE` to a local build.
5. **Repeatability spot-check** — run `--dry-run` twice with the same seed;
   the plan must be identical (per host, since the frequency pool is
   recorded in `run_metadata.env`).

## 7. Per-host registry

Fill one row per onboarded system:

| SYSTEM id | hostname | CPU model | GP / fixed counters | nmi_watchdog | core events (GP + fixed) | cpu-base-freq | RAPL domains | SMT topology | notes |
|---|---|---|---|---|---|---|---|---|---|
| `intel` | (i3-10110U host) | Intel Core i3-10110U (Comet Lake) | 4 / 3 | 1 | `UNHALTED_REFERENCE_CYCLES`, `CPU_CLK_THREAD_UNHALTED:THREAD_P`, `INSTRUCTIONS_RETIRED`, `LLC_MISSES`, `UOPS_RETIRED:ALL`, `L2_RQSTS:MISS` (3 GP + 3 fixed) | 2100 | PKG only (no DRAM) | 2C/4T | `disable-dram-formula: true`; userspace governor via `intel_pstate=disable` |
| | | | | | | | | | |

Known caveats to record per host:

- **AMD**: some deployments read MSRs from a specific CPU; when choosing
  `AVAILABLE_CPUS` keep the MSR-reading CPU out of the manipulated set
  (same constraint documented for the contention scenario in `.env`).
- Any host where `perf stat` shows the max group multiplexing heavily: that
  is normal when many cgroups are monitored, but a `time_running ≈ 0` result
  means the group never schedules — reduce events.
