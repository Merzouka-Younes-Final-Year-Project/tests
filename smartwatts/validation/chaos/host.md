# Host configuration notes — SmartWatts chaos on AMD (Ryzen 3 3100)

This file records **how the AMD configuration for `validation/chaos/` was
determined** on this host, following the counter-budget methodology in
`smartwatts/docs/issues.md`. It is per-host: re-derive it on any other machine.

## Host identity

- CPU: **AMD Ryzen 3 3100** (4 cores / 8 threads, SMT on)
- Family/model: **family 17h model 113** (Zen 2, Matisse)
- Kernel: `7.0.12-201.fc44.x86_64` (Fedora)
- NMI watchdog: **enabled** (`/proc/sys/kernel/nmi_watchdog = 1`)
- Available frequency steps: **3.60 / 2.80 / 2.20 GHz** → base = **3600 MHz**
- Perf: `perf` CLI installed (`7.1.6-201.fc44`)

`.env` (`tests/.env`): `SYSTEM=amd`,
`SMARTWATTS_VALIDATION_CHAOS_AVAILABLE_CPUS=2-3,6-7`.

## Counter budget (the decisive facts)

1. **How many counters, and are there fixed counters?**
   - Kernel evidence: `/sys/bus/event_source/devices/cpu/format/` exposes only
     `event,umask,cmask,edge,inv` — **no fixed-counter format**. Zen 2 has
     **6 general-purpose counters per core and 0 fixed counters** (unlike the
     Intel Comet Lake case in `issues.md`, which has 4 GP + 3 fixed).
   - Sensor evidence (ground truth): hwpc-sensor startup log prints
     `pmu: found amd64_fam17h_zen2 ... 6 counters (6 general, 0 fixed)`.

2. **How many counters are free?** The NMI watchdog reserves 1 GP counter, so
   **5 GP free**. Budget check (`issues.md` formula):
   `GP demand = GP events + (1 if watchdog) ≤ GP budget (6)`.
   - A **5-event core group uses 5 GP + 1 watchdog = 6 of 6 → fits exactly**.
   - 6 events would NOT fit → 5 is the maximum. This is why the AMD group has
     5 events (vs 6 on Intel).

## Event selection (which names, and why these)

The sensor (`powerapi/hwpc-sensor`) resolves events through its **bundled
libpfm4**, not perf. The names must exist in the `amd64_fam17h_zen2` libpfm4
table **and** be encodable by the sensor. The three SmartWatts-required events
are the same ones already validated in the repo's MongoDB stack
(`docker-compose-amd.yaml`): `CYCLES_NOT_IN_HALT`, `RETIRED_INSTRUCTIONS`,
`RETIRED_UOPS`.

Two more events were added to reach 5. Candidate names were checked against
the sensor's own libpfm4:

| Method | What it tells you |
|---|---|
| `strings /usr/lib64/libpfm.so.4` | the event-name table for every PMU family |
| `nm -D ...libpfm.so.4` | exported API (`pfm_find_event`, `pfm_get_event_info`, …) |
| `ctypes` calls to `pfm_find_event` on the sensor image's `libpfm.so.4.13.0` | whether a name resolves in the table |
| **run the sensor with the candidate** | whether the name is actually *encodable* (the decisive test) |

Results of the empirical sweep (each candidate = the 3 base events + 1
candidate, sensor started, log checked for `Failed to add event`):

- **Accepted:** `RETIRED_BRANCH_INSTRUCTIONS`, `L2_PREFETCH_MISS_L3`,
  `MISALIGNED_LOADS`, `RETIRED_NEAR_RETURNS`, `RETIRED_FAR_CONTROL_TRANSFERS`,
  `RETIRED_FUSED_INSTRUCTIONS`, `UOPS_QUEUE_EMPTY`, `L2_BTB_CORRECTION`, …
- **Rejected:** `REQUESTS_TO_L2_GROUP1` (findable by libpfm but not encodable
  by the sensor → `config: cli: Failed to add event ... to group 'core'`),
  `L1_DTLB_MISS`.

**Chosen 5-event group** (all GP, verified counting):
`CYCLES_NOT_IN_HALT`, `RETIRED_INSTRUCTIONS`, `RETIRED_UOPS`,
`RETIRED_BRANCH_INSTRUCTIONS`, `L2_PREFETCH_MISS_L3`.

## MSR and RAPL selection

- **msr**: `TSC`, `APERF`, `MPERF` — the standard MSR trio, present on AMD
  (`msr/aperf`, `msr/mperf`, `msr/tsc` shown by `perf list`). No change.
- **rapl**: `RAPL_ENERGY_PKG`. AMD Zen 2 exposes package energy via MSR
  0xc0010299; the host shows `power/events/energy-pkg` and the `intel-rapl`
  powercap zone (Fedora's RAPL driver binds AMD Zen). Verified live: the
  sensor's `rapl.csv` fills with sane cumulative energy values and
  `time_enabled == time_running`.
- **No DRAM domain** → keep `disable-dram-formula: true` in the formula config.

## Formula config

`cpu-base-freq` is the one host-specific value. Intel uses 2100 (i3-10110U
base 2.1 GHz); this host's base is **3.6 GHz → `cpu-base-freq: 3600`** (from
`cpupower frequency-info` available steps 3.60/2.80/2.20 GHz). Shipped as
`validation/chaos/config_smartwatts_csv_amd.json` and mounted by
`docker-compose-amd.yaml`; `chaos.sh` copies the per-`SYSTEM` config into
`data/` for `extract-error.sh --replay`.

## Feasibility check in chaos.sh (`_check_pmu_group`)

Uses **perf** names (not libpfm names). Verified present in `perf list hw`:
`cycles, instructions, uops_retired, branches, cache-misses` — a 5-event
group matching the sensor's. `chaos.sh` now selects the event string
per `$SYSTEM`:

- `amd` → `cycles,instructions,uops_retired,branches,cache-misses`
- default (intel) → the existing 6-event Intel string

## Live verification performed

1. `bash -n validation/chaos.sh` — OK.
2. `docker compose -f validation/chaos/docker-compose-amd.yaml up -d` → sensor
   log: `pmu: found amd64_fam17h_zen2 ... 6 counters (6 general, 0 fixed)`,
   then `configuration is valid, starting monitoring...`.
3. All three CSVs produced with sane values: `rapl.csv`
   (`RAPL_ENERGY_PKG`), `msr.csv` (`TSC/APERF/MPERF`), `core.csv` (5 events)
   — nonzero counts on busy cgroups, `time_enabled == time_running` (no
   multiplexing in a single-target window).
4. `docker compose ... down`; test CSVs cleaned.

## Run

From `tests/`:

```bash
# preview the seeded phase plan without touching the host
./smartwatts/validation/chaos.sh --dry-run 300

# short live smoke test
./smartwatts/validation/chaos.sh 90

# full run (data collection only; formula replay happens afterwards)
./smartwatts/validation/chaos.sh 300

# post-hoc formula replay + error metrics on the saved run
./smartwatts/validation/chaos/extract-error.sh smartwatts/validation/chaos/data --replay
```

The live run needs `sudo` (sudo creds are cached via `sudo -v` at startup) and
`perf` for the feasibility check.
