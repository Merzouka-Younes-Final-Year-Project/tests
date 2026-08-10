# system.md — Integrating a new system (server) into the chaos pipeline

This document is the **single source of truth** for onboarding a new server
into the SmartWatts chaos experiment (`validation/chaos.sh`). It is host-
agnostic, with two fully worked examples: the Intel i3-10110U host
(`SYSTEM=intel`) and the AMD Ryzen 3 3100 host (`SYSTEM=amd`). It supersedes
the former per-host `host.md`; per-host derivations live in the registry (§8)
with the reasoning kept inline in the worksheets below.

Most of the pipeline is shared and host-independent:

- `validation/chaos.sh` — the runner (seeded-random multi-phase experiment)
- `validation/chaos/gen_plan.py` — phase-plan generator
- `validation/chaos/extract-error.sh` + `extract_error.py` — post-hoc error
  metrics (wired up as the scenario's `result` hook)
- `validation/chaos/experiment/<SYSTEM>/data/` — collected sensor CSVs
  (sensor-csv/, manifest, timestamps, run metadata) plus per-image inference
  output (`<tag>/`), and `experiment/<SYSTEM>/results/<tag>/` for curated
  graphs + metrics

What is per-host (all keyed on the `SYSTEM` id from `.env`):

| Artifact | Purpose |
|---|---|
| `validation/chaos/docker-compose-${SYSTEM}.yaml` | hwpc-sensor command (events, CSV output); formula under `profiles: ["replay"]` (optional, see below) |
| `validation/chaos/config_smartwatts_csv_${SYSTEM}.json` | formula config; `cpu-base-freq` is host-specific |
| `CHAOS_CORE_EVENTS_${SYSTEM}` constant + selection branch in `validation/chaos.sh` | core event group for the perf feasibility check (must match the compose file) |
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
- **perf** installed (event-group feasibility check
  `sudo perf stat -e '{...}' -a -- sleep 2`).
- **docker** with the stress-ng image used by the `./stress-ng` wrapper
  (`ghcr.io/colinianking/stress-ng`).
- **sudo** rights for the user running the scripts.
- Recommended (noise hygiene, see `smartwatts/docs/issues.md`):
  `isolcpus=<cpus> nohz_full=<cpus> rcu_nocbs=<cpus>` on the kernel command
  line (`_check_isolcpus`), and suspend/hibernate masked so the PMU cannot be
  corrupted by a resume cycle.

## 2. Host introspection worksheet

Run these on the new server and record the values — they are the inputs to
every per-host artifact:

| Command | What it feeds |
|---|---|
| `lscpu` | CPU model, family/model, SMT topology → `AVAILABLE_CPUS` (§5) |
| `cat /proc/sys/kernel/nmi_watchdog` | 0/1 → GP counter budget (§3) |
| `cpupower frequency-info` | available frequency steps (chaos freq pool), base frequency (→ `cpu-base-freq`), boost support |
| `cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors` | userspace governor present (§1) |
| hwpc-sensor startup log: `pmu: found <family> ... N counters (N general, M fixed)` | **ground truth** for GP/fixed counter counts and RAPL domains |
| `ls /sys/bus/event_source/devices/cpu/format/` | kernel-level counter evidence (see caveat below) |
| `perf list hw` / `perf list msr` | perf-name availability for the feasibility check (§3.1) |

Caveats:

- The hwpc-sensor log line reports the *static* libpfm model table, which can
  overstate the counters your CPU actually exposes. The `perf stat` empirical
  test (§3) is the ground truth for scheduling.
- On AMD, `/sys/bus/event_source/devices/cpu/format/` exposes only
  `event,umask,cmask,edge,inv` — no fixed-counter formats (Zen 2 has 0 fixed
  counters). Intel exposes fixed-counter formats.

Worked examples:

- **Intel i3-10110U** (Comet Lake, 2C/4T): `pmu: found` reports **4 GP + 3
  fixed**; watchdog = 1; base freq 2.1 GHz; freq steps 400–2500 MHz
  (15 steps); RAPL PKG only.
- **AMD Ryzen 3 3100** (Zen 2, family 17h model 113, 4C/8T): `pmu: found
  amd64_fam17h_zen2 ... 6 counters (6 general, 0 fixed)`; watchdog = 1; base
  freq 3.6 GHz; freq steps 3.60 / 2.80 / 2.20 GHz; RAPL PKG only (MSR
  0xc0010299, Fedora's `intel-rapl` powercap binds AMD Zen).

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
   GP demand   = (GP-only events) + (1 if nmi_watchdog enabled)
   GP budget   = GP counters per logical CPU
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

**Maximization rule:** use **as many counters as the budget allows** — the
group must be as large as possible, never a smaller subset "for safety".
More core events give the formula more features to model power from. Prove
maximality: add one more candidate event to the group; it must **fail to
schedule** (`time_running ≈ 0`), confirming the group is at the budget limit
(AMD: 5 fit, 6 do not; Intel: 6 fit, 7 do not). A group that still schedules
with the extra event is undersized — replace an event with the missing one.

The group must include the SmartWatts-required events. They differ per vendor:

- **Intel** (fixed twins, free): `UNHALTED_REFERENCE_CYCLES` (fixed 2),
  `CPU_CLK_THREAD_UNHALTED:THREAD_P` (fixed 1), `INSTRUCTIONS_RETIRED`
  (fixed 0).
- **AMD** (all GP): `CYCLES_NOT_IN_HALT`, `RETIRED_INSTRUCTIONS`,
  `RETIRED_UOPS` — the trio already validated in the repo's MongoDB stack
  (`docker-compose-amd.yaml`).

### Worked example — Intel i3-10110U, `SYSTEM=intel`

4 GP + 3 fixed, watchdog on → 3 GP free. Chosen set:
**6 events = 3 GP + 3 fixed** (7 events would not fit — the 3 GP-only events
plus watchdog would need 4 GP):

| Event | Counter |
|---|---|
| `UNHALTED_REFERENCE_CYCLES` | fixed 2 |
| `CPU_CLK_THREAD_UNHALTED:THREAD_P` | fixed 1 |
| `INSTRUCTIONS_RETIRED` | fixed 0 |
| `LLC_MISSES` | GP |
| `UOPS_RETIRED:ALL` | GP |
| `L2_RQSTS:MISS` | GP |

### Worked example — AMD Ryzen 3 3100, `SYSTEM=amd`

6 GP + 0 fixed, watchdog on → 5 GP free. Budget check:
`GP demand = 5 events + 1 watchdog = 6 of 6 → fits exactly`; 6 events would
NOT fit → **5 is the maximum**. Chosen 5-event group (all GP, verified
counting):

| Event | Counter |
|---|---|
| `CYCLES_NOT_IN_HALT` | GP |
| `RETIRED_INSTRUCTIONS` | GP |
| `RETIRED_UOPS` | GP |
| `RETIRED_BRANCH_INSTRUCTIONS` | GP |
| `L2_PREFETCH_MISS_L3` | GP |

### 3.1 Dual namespace: libpfm4 (sensor) vs perf (feasibility check)

The sensor (`powerapi/hwpc-sensor`) resolves events through its **bundled
libpfm4**, while `_check_pmu_group` in `chaos.sh` uses **perf** names. The
chosen group therefore needs names that exist **and are encodable in both
namespaces**, 1:1:

- On Intel the same names (`UNHALTED_REFERENCE_CYCLES`, …) resolve in both
  perf and libpfm4 — no mapping needed.
- On AMD the namespaces diverge. The perf twins of the libpfm4 group above:
  `cycles, instructions, uops_retired, branches, cache-misses` (verified
  present in `perf list hw`).

### 3.2 Encodability sweep (findable ≠ encodable)

A libpfm4 name can resolve in the table yet still not be encodable by the
sensor (it fails at startup with
`config: cli: Failed to add event ... to group 'core'`). Candidate names must
be checked against the sensor's own libpfm4:

| Method | What it tells you |
|---|---|
| `strings /usr/lib64/libpfm.so.4` | the event-name table for every PMU family |
| `nm -D ...libpfm.so.4` | exported API (`pfm_find_event`, `pfm_get_event_info`, …) |
| `ctypes` calls to `pfm_find_event` on the sensor image's `libpfm.so.4.13.0` | whether a name resolves in the table |
| **run the sensor with the candidate** | whether the name is actually *encodable* (the decisive test) |

AMD sweep results (each candidate = the 3 base events + 1 candidate, sensor
started, log checked for `Failed to add event`):

- **Accepted:** `RETIRED_BRANCH_INSTRUCTIONS`, `L2_PREFETCH_MISS_L3`,
  `MISALIGNED_LOADS`, `RETIRED_NEAR_RETURNS`,
  `RETIRED_FAR_CONTROL_TRANSFERS`, `RETIRED_FUSED_INSTRUCTIONS`,
  `UOPS_QUEUE_EMPTY`, `L2_BTB_CORRECTION`, …
- **Rejected:** `REQUESTS_TO_L2_GROUP1` (findable by libpfm4 but not encodable
  by the sensor), `L1_DTLB_MISS`.

## 4. MSR and RAPL selection

Same maximization rule as §3: monitor **every RAPL domain and MSR the host
exposes** (subject to the sensor supporting them and the formula handling
them). Enumerate first, then include all:

```bash
perf list power        # RAPL events actually exposed: energy-pkg, energy-ram, ...
ls /sys/class/powercap/intel-rapl:*/name  # powercap zones (independent of vendor driver)
perf list msr          # MSR events: msr/tsc, msr/aperf, msr/mperf, ...
```

- **msr**: `TSC`, `APERF`, `MPERF` — the standard MSR trio, present on both
  vendors (`msr/tsc`, `msr/aperf`, `msr/mperf` shown by `perf list`); include
  any additional MSRs the sensor supports and the host exposes. For a
  host-agnostic list of plausible MSRs (including `msr/irperf` on AMD Zen+ and
  `msr/smi`) and their presence checks, see `smartwatts/docs/setup.md` §4.
- **rapl**: `RAPL_ENERGY_PKG` on both. On AMD Zen 2 package energy is exposed
  via MSR 0xc0010299; verified live — `rapl.csv` fills with sane cumulative
  energy values and `time_enabled == time_running`. Add every extra domain
  found above (e.g. `RAPL_ENERGY_DRAM`, cores, uncore) to the sensor's rapl
  group.
- **No DRAM domain** on either host → `disable-dram-formula: true`. On a
  server that exposes `RAPL_ENERGY_DRAM` you may want `false` (adjust the
  sensor's rapl group accordingly); a DRAM-aware formula config with
  `disable-dram-formula: false` uses that energy directly.

## 5. Per-host artifacts (keyed on `SYSTEM`)

For a new system, create/edit these, all keyed on its `SYSTEM` id:

1. **`docker-compose-${SYSTEM}.yaml`** — sensor service (core group from §3
   with the **maximal** event set, plus rapl/msr groups covering **every
   exposed RAPL domain and MSR** per §4, CSV output to
   `./experiment/${SYSTEM}/data/sensor-csv`, O_EXCL so the directory must be
   cleaned before capture — `chaos.sh` does this). A `formula-csv` service
   under `profiles: ["replay"]` mounting `config_smartwatts_csv_${SYSTEM}.json`
   is kept for manual `docker compose --profile replay ... up formula-csv`
   runs, but the `infer`/`all` commands replay through plain `docker run`
   instead (see below). The `data/` subdirectories are created with 777
   permissions by `chaos.sh` before `up -d`; docker must not recreate them.
   Start with `docker-compose-intel.yaml` or `docker-compose-amd.yaml` as the
   template.
2. **`config_smartwatts_csv_${SYSTEM}.json`** — the csv-in/csv-out formula
   config (`/data/input/{rapl,msr,core}.csv` → PowerReport + FormulaReport in
   `/data/output`). Host-specific fields:
   - **`cpu-base-freq`** — the CPU's base frequency in MHz (Intel 2100, AMD
     3600). A wrong value biases the formula's power model.
   - **`disable-dram-formula`** — per §4.
   **Naming pitfall:** `_init_dirs` copies
   `config_smartwatts_csv_${SYSTEM}.json` into
   `experiment/<SYSTEM>/data/config_smartwatts_csv.json` and **silently falls
   back to the generic `config_smartwatts_csv.json`** (Intel, `cpu-base-freq:
   2100`) when the `_${SYSTEM}` variant is missing — follow the naming exactly
   and check the copied file's `cpu-base-freq` after a run. (The `infer`
   replay path likewise uses `_csv_config`, preferring `_${SYSTEM}`.)
3. **`validation/chaos.sh`** — add a `CHAOS_CORE_EVENTS_${SYSTEM}` constant
   with the *perf-compatible* event string from §3.1, and extend the
   selection branch (currently a hardcoded `if [[ "$SYSTEM" == "amd" ]]` →
   `CHAOS_CORE_EVENTS_AMD`, default → `CHAOS_CORE_EVENTS_INTEL`). The string
   must stay in sync with the compose file's core group.
4. **`.env`** (see also `.env.example`):
   - `SYSTEM=<id>` — loads `docker-compose-${SYSTEM}.yaml` and the matching
     config/event string;
   - `SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS=<list>` (format `1,2-4,5,6`)
     — CPUs chaos may manipulate and pin stress-ng workers to. **Must not
     contain CPU 0** (the orchestrator stays pinned to 0); all listed CPUs
     must be online. Pick topology-aware (e.g. one thread per physical core,
     excluding housekeeping/IRQ CPUs). AMD host uses `2-3,6-7`.
   - `SMARTWATTS_VALIDATION_CHAOS_PHASE_LEN` / `..._VALIDATION_INTERVAL` /
      `..._SEED` — optional, defaults in `chaos.sh`;
   - `WORKLOAD_CPU`, `IDLE_CPUS`, `IRQ_CPU`, `FREQUENCY` — consumed by
     `common.sh` helpers (`_reduce_noise` locks `WORKLOAD_CPU` at
     `FREQUENCY`, pins IRQs to `IRQ_CPU`, etc.); set consistently with the
     new host. On AMD, keep the MSR-reading CPU out of the manipulated set.

## 6. Onboarding validation checklist

On the new server, in order:

1. **Event group feasibility + maximality** — `perf stat` (§3) with the
   chosen core events; the group must count, and adding one more event must
   fail to schedule (proving the budget is fully used, §3 maximization
   rule). `chaos.sh` re-checks the group before every run and aborts
   otherwise.
2. **Static checks** — `bash -n validation/chaos.sh` and
   `docker compose -f validation/chaos/docker-compose-${SYSTEM}.yaml config -q`.
3. **Live sensor gate** — `docker compose ... up -d` and inspect the log:
   - `pmu: found <family> ... N counters (N general, M fixed)` matches the
     introspection (§2);
   - no `Failed to add event ... to group 'core'`;
   - `configuration is valid, starting monitoring...`.
   Then verify the CSVs: `core.csv` has one column per chosen event and
   `rapl.csv`/`msr.csv` have one column per chosen domain/MSR; nonzero counts
   on busy cgroups and `time_enabled == time_running` (no multiplexing in a
   single-target window); cumulative `rapl.csv` energy sane.
4. **Dry run** — `./smartwatts/validation/chaos.sh --dry-run <total>`: prints
   the available frequency pool and the seeded phase plan (including the
   injected validation phases). No host state is touched.
5. **Repeatability spot-check** — run `--dry-run` twice with the same seed;
   the plan must be identical (per host, since the frequency pool is recorded
   in `run_metadata.env`).
6. **Short live run** — `./smartwatts/validation/chaos.sh collect 90`; verify
   afterwards: `experiment/<SYSTEM>/data/sensor-csv/{rapl,msr,core}.csv`
   non-empty, `experiment/<SYSTEM>/data/manifest.csv` one row per (phase, CPU)
   with sane timestamps, `experiment/<SYSTEM>/data/timestamps.csv` phase
   boundaries (end ≈ start + phase_len + worker margin),
   `experiment/<SYSTEM>/data/run_metadata.env` records seed / CPU list / freq
   pool, and `experiment/<SYSTEM>/data/config_smartwatts_csv.json` (copied by
   `collect`) has the right `cpu-base-freq` (§5).
7. **Replay + metrics** —
   `./smartwatts/validation/chaos.sh infer` then
   `./smartwatts/validation/chaos.sh result` (or `... all <t>` for the whole
   collect→infer→result chain): the formula produces
   `experiment/<SYSTEM>/data/<tag>/` PowerReports from the captured CSVs, and
   `result` yields attribution ratio / relative error / WAPE plus a plot under
   `experiment/<SYSTEM>/results/<tag>/`. If the stock
   `powerapi/smartwatts-formula` image cannot read the CSVs, pass the image on
   the CLI (`chaos.sh infer myregistry/smartwatts:v2`) or change the script's
   `INFER_IMAGES` default.
8. **Record the host** — fill a row in the registry (§8) with the evidence.

## 7. Run

From `tests/`:

```bash
# preview the seeded phase plan without touching the host
./smartwatts/validation/chaos.sh --dry-run 300

# short live smoke test (sensor CSV capture only)
./smartwatts/validation/chaos.sh collect 90

# full run: collect + formula replay + error metrics (archives previous run)
./smartwatts/validation/chaos.sh all 300

# or stepwise: capture, then replay per image, then compute metrics
./smartwatts/validation/chaos.sh collect 300
./smartwatts/validation/chaos.sh infer vmerv/smartwatts:xgboost
./smartwatts/validation/chaos.sh result vmerv/smartwatts:xgboost
```

`collect` needs `sudo` (sudo creds are cached via `sudo -v` at startup) and
`perf` for the feasibility check. `infer`/`result`/`all` are fully offline and
run their formula containers on `experiment/<SYSTEM>/data/<tag>/`.

## 8. Per-host registry

One row per onboarded system:

| SYSTEM id | CPU model | GP / fixed counters | nmi_watchdog | core events (sensor group / perf string) | cpu-base-freq | RAPL domains | SMT topology | `.env` CPUs | notes |
|---|---|---|---|---|---|---|---|---|---|
| `intel` | Intel Core i3-10110U (Comet Lake) | 4 / 3 | 1 | `UNHALTED_REFERENCE_CYCLES`, `CPU_CLK_THREAD_UNHALTED:THREAD_P`, `INSTRUCTIONS_RETIRED`, `LLC_MISSES`, `UOPS_RETIRED:ALL`, `L2_RQSTS:MISS` / same (no mapping) | 2100 | PKG only (no DRAM) | 2C/4T | 2 + 1,3 (via `.env`) | `disable-dram-formula: true`; userspace governor via `intel_pstate=disable`; same names in perf and libpfm4 |
| `amd` | AMD Ryzen 3 3100 (Zen 2, fam 17h mod 113) | 6 / 0 | 1 | `CYCLES_NOT_IN_HALT`, `RETIRED_INSTRUCTIONS`, `RETIRED_UOPS`, `RETIRED_BRANCH_INSTRUCTIONS`, `L2_PREFETCH_MISS_L3` / `cycles,instructions,uops_retired,branches,cache-misses` | 3600 | PKG only (no DRAM) | 4C/8T | `2-3,6-7` | 5 GP + 1 watchdog = 6 of 6 (5 is max); keep MSR-reading CPU out of manipulated set; kernel 7.0.12-201.fc44 |
| | | | | | | | | | |

Caveats to record per host:

- Any host where `perf stat` shows the max group multiplexing heavily: normal
  when many cgroups are monitored, but a `time_running ≈ 0` result means the
  group never schedules — reduce events.
- AMD hosts: some deployments read MSRs from a specific CPU; when choosing
  `AVAILABLE_CPUS` keep the MSR-reading CPU out of the manipulated set (same
  constraint documented for the contention scenario in `.env`).
