# setup.md — Setting up SmartWatts on a new host

This document is the host-side preparation guide for bringing up the
SmartWatts stack (hwpc-sensor + smartwatts-formula, MongoDB or CSV mode) on a
machine it has never run on. Its goal: **gather as much information about the
host as possible** so the deployment captures every available counter,
RAPL domain and MSR — more data sources mean a better-informed formula and
more trustworthy validation results.

Related documents:

- `stack.md` — pipeline architecture, compose/config variants, CSV behaviour
- `issues.md` — counter problems: PMU corruption, event-group scheduling, how
  to discover and plan counter selection (host-agnostic)
- `formula.md`, `test.md`, `attr.md`, `smt.md`, `overhead.md`,
  `validation.md` — the experiment families
- `../../docs/framework.md` (parent repo) — overall methodology

---

## 1. Host requirements checklist

- **Real hardware, not a VM** — RAPL and perf counters are not available (or
  are fake) under virtualization.
- **Docker + docker compose**, with `sudo` rights for the user running the
  stack (`hwpc-sensor` runs `--privileged --pid=host`).
- **perf** installed (`perf list`, `perf stat`).
- **cpupower** installed (frequency steps, base frequency, governor).
- **msr kernel module** loaded (`sudo modprobe msr`) and, optionally,
  msr-tools (`rdmsr`) for direct MSR reads.
- **cgroup support** (v1 or v2) — the sensor monitors process cgroups.
- For noise-sensitive experiments: `isolcpus=<cpus> nohz_full=<cpus>
  rcu_nocbs=<cpus>` boot parameters, `userspace` CPU-frequency governor
  available, and **suspend/hibernate masked** (a resume cycle can silently
  corrupt PMU counters — `issues.md` Issue 1).
- `tests/.env` configured (`SYSTEM`, `WORKLOAD_CPU`, `IDLE_CPUS`,
  `IRQ_CPU`, ...) — all scripts source `tests/common.sh`.

## 2. Information-gathering worksheet

Fill this in on the new host; every row feeds one of the configuration
artifacts below.

| Fact | Command / source | Feeds |
|---|---|---|
| CPU model, family, SMT topology | `lscpu`, `grep -m1 "model name" /proc/cpuinfo` | event names, `AVAILABLE_CPUS` |
| GP / fixed counter counts | hwpc-sensor log `pmu: found ... N counters (N general, M fixed)`; kernel fallback `/sys/bus/event_source/devices/cpu/format/` | max event group (§4) |
| NMI watchdog status | `cat /proc/sys/kernel/nmi_watchdog` | GP budget (§4) |
| Available frequency steps, base freq, boost | `cpupower frequency-info` | `cpu-base-freq`, freq experiments |
| Available governors | `cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_available_governors` | experiment feasibility |
| RAPL domains | `perf list power`, `ls /sys/class/powercap/intel-rapl:*/name` | rapl group (§6) |
| Available MSRs | `perf list msr`, `ls /sys/bus/event_source/devices/msr/events/` | msr group (§5) |
| cgroup controller version | `stat -fc %T /sys/fs/cgroup/` | sensor targets |
| Kernel version | `uname -r` | record for reproducibility |

## 3. Counter topology & maximal event group

The core event group must be the **largest set of events that still schedules
as one perf group** — never ship a smaller subset "for safety". More core
events give the formula more features to model power from.

Summary of the budget rules (full treatment in `issues.md`):

```
GP demand   = (GP-only events) + (1 if nmi_watchdog enabled)
GP budget   = GP counters per logical CPU
Fixed demand = fixed-twin events (fixed counters are free but only for their events)
Group fits iff GP demand ≤ GP budget and fixed demand ≤ fixed counters.
```

Worked examples:

- **Intel i3-10110U** (4 GP + 3 fixed, watchdog on): 3 GP + 3 fixed = 6
  events; 7 would not fit.
- **AMD Ryzen 3 3100** (6 GP + 0 fixed, watchdog on): 5 GP events; 6 would
  not fit (5 + 1 watchdog = 6 of 6).

Two namespace checks apply to the chosen group:

1. **Scheduling** — `sudo perf stat -e '{events}' -a -- sleep 2` must count
   (`time_running ≈ 0` means the group never schedules).
2. **Maximality** — adding one more event must fail to schedule; if it still
   schedules, the group is undersized.
3. **Encodability** — the sensor resolves names via its **bundled libpfm4**
   (perf-compatible names are not enough). A name that resolves in libpfm4
   can still fail to encode (`Failed to add event ... to group 'core'` at
   startup) — always run the sensor with the final group (`issues.md`
   "How to plan your event selection").

## 4. MSR selection — plausible host-agnostic suggestions

The msr group is not vendor-locked: these MSRs exist on almost every x86
platform and give useful signals for power/frequency modelling. Prefer the
ones that match what you want to measure, then confirm presence (below).

| perf name | What it measures | Why it is useful | Where |
|---|---|---|---|
| `msr/tsc` | timestamp counter | wall-time reference | Intel + AMD, always |
| `msr/aperf` | actual frequency counter | effective frequency (actual/ratio) | Intel + AMD |
| `msr/mperf` | max frequency counter | ratio with `aperf` → effective frequency (feeds the formula's frequency model) | Intel + AMD |
| `msr/irperf` | improved APERF (finer resolution) | more accurate frequency ratio where present | AMD Zen+, some newer Intel |
| `msr/rapl/energy-pkg` | package energy (RAPL) | power reference without a power meter | RAPL-capable Intel + AMD |
| `msr/smi` | SMI count | OS/firmware interference indicator (noise detection) | Intel (SMI MSR 0x34); check presence on AMD |

How to check presence (do not assume — addresses and names differ):

```bash
sudo modprobe msr
perf list msr                                        # events perf can read
ls /sys/bus/event_source/devices/msr/events/        # event names (e.g. tsc, aperf, mperf)
sudo rdmsr -a <address>                             # direct read, if you know the address
```

Then verify the sensor accepts the chosen names — the sensor uses **libpfm4**
names, not perf names (`TSC`, `APERF`, `MPERF` are the ones already used in
this repo; keep the list to what the sensor accepts, tested at startup).

## 5. RAPL domain selection

Monitor **every RAPL domain the host exposes** (subject to formula support):

| perf name | Domain | Where |
|---|---|---|
| `energy-pkg` | whole package | Intel + AMD |
| `energy-cores` | core domain (PP0) | Intel only |
| `energy-gpu` | graphics (PP1) | Intel with iGPU |
| `energy-ram` | DRAM | servers/EPP laptops; not on client Intel or AMD Zen 2 |
| `energy-psys` | platform | some platforms (ACPI) |

Presence check: `perf list power` and
`ls /sys/class/powercap/intel-rapl:*/name`.

In the formula config: `disable-dram-formula: true` when no DRAM domain is
exposed (both current hosts); `false` on a DRAM-exposing server so the
formula can use DRAM energy directly.

## 6. Per-host configuration assembly

1. **Compose file** (`docker-compose-${SYSTEM}.yaml`, MongoDB or CSV mode —
   see `stack.md`): sensor command with the maximal core group (§3), all
   exposed RAPL domains (§5) and all chosen MSRs (§4).
2. **Formula config** (`config_smartwatts.json` / csv variant):
   - `cpu-base-freq` — base frequency in MHz from `cpupower frequency-info`
     (a wrong value biases the power model);
   - `disable-dram-formula` per §5;
   - `sensor-reports-frequency` — 1000 Hz for the standard experiments,
     240000 Hz for short DVFS-style phases (`config_smartwatts_dvfs.json`).
3. **`.env`** — `SYSTEM`, workload/idle/IRQ CPUs, frequency, noise settings.

## 7. Verification checklist

1. `bash -n` on any edited script; `docker compose -f
   docker-compose-${SYSTEM}.yaml config -q` on the compose file.
2. **Sensor startup log**: `pmu: found <family> ... N counters (N general,
   M fixed)` matches introspection; no `Failed to add event ... to group
   'core'`; `configuration is valid, starting monitoring...`.
3. **CSVs/DB sane**: one column per chosen event/domain/MSR; nonzero counts
   on busy cgroups; `time_enabled == time_running` in a single-target window
   (multiplexing with many cgroups is normal — `time_running ≈ 0` is the
   failure mode); cumulative `rapl` energy increasing.
4. **Compare against `issues.md` failure signs**: zeroed counters (Issue 1,
   suspend/resume), `<not counted>` groups (Issue 2, group too large).
5. Run one short experiment (`test.sh` or a `--dry-run` of the chaos runner)
   and inspect the produced reports before committing to full runs.
