# Issue: hwpc-sensor produces zero (or garbage) performance counter data

Two distinct problems were encountered, both presenting with the same symptom
("core event values are zero for all monitored targets"). One was transient
and fixed by a reboot; the other is a permanent configuration problem related
to how event groups are selected. Both are documented below with the fixes
that were applied and additional proposed fixes.

---

## Issue 1 — Suspend/resume corrupts PMU counter state (fixed by reboot)

### Symptom

After the host was suspended to sleep (08:52) and resumed, every performance
counter measurement stopped producing data:

```
$ sudo perf stat -e '{cycles,instructions}' -G <cgroup> -a -- sleep 2
<not counted>  cycles
<not counted>  instructions
```

Even the simplest 2-event cgroup group reported `<not counted>`. The hwpc-sensor
deployed in docker reported zero values for every monitored cgroup, and the
custom probe (`probe/perf_cgroup_probe`) read garbage `time_enabled` values
(e.g. 566 s / 340 s for a 2 s window) on some CPUs.

### Root cause

On this kernel (Fedora `7.1.5-200.fc44`), a suspend/resume cycle corrupts the
state of the PMU (performance monitoring unit) hardware/software state: after
resume, the hardware counters no longer produce valid data, even for trivial
event groups. The only way to restore a functional PMU is a full reboot, which
re-initializes the counter hardware from scratch.

This was the first symptom observed in the investigation and initially pointed
toward a false root cause ("the kernel never schedules cgroup-attached event
groups"). A reboot disproved that theory.

### Fix applied

- Reboot the host. No code change was required.
- After reboot, the same command counts normally:
  `perf stat -e '{cycles,instructions}' -G <cgroup> -a -- sleep 2` returned
  27.6B cycles / 34.3B instructions.

### Proposed fixes (preventive)

1. **Validate the PMU after every resume.** Run a trivial system-wide group
   test and check that counts are nonzero and `time_enabled` is sane:
   ```bash
   perf stat -e '{cycles,instructions}' -a -- sleep 1
   ```
   If the output shows `<not counted>` or `time_enabled/time_running ≈ 0`,
   the PMU is corrupted and the host must be rebooted before measurements
   are trusted.
2. **Disable suspend on measurement hosts** so the corruption cannot occur:
   ```bash
   sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
   ```
3. **Watch for kernel updates** that fix PMU resume handling; retest after
   upgrades.
4. Optional: add a watchdog to the monitoring pipeline that flags ticks where
   `time_enabled == 0` or event values are zero for a busy target, so stale
   data is not silently fed into the formula.

---

## Issue 2 — Event group exceeds the available hardware counters (group selection criteria)

### Symptom

The sensor's `core` group was configured with **6 events**:

```
CPU_CLK_THREAD_UNHALTED:REF_P
CPU_CLK_THREAD_UNHALTED:THREAD_P
LLC_MISSES
INSTRUCTIONS_RETIRED
UOPS_RETIRED:ALL
L2_RQSTS:MISS
```

The group **never scheduled**: every read showed `time_enabled ≈ 0`,
`time_running ≈ 0` and zero counts for every monitored cgroup. The SmartWatts
formula therefore only ever emitted power reports for the `rapl` target
(computed directly from `RAPL_ENERGY_PKG`) and never for any container/process
target.

### How event group scheduling works (the selection criteria)

- Perf events are opened as a **group** (a leader + followers). The kernel
  only schedules the group if **every** event in it can be assigned a hardware
  counter **at the same time**. If even one event cannot fit, the whole group
  is never scheduled (`time_enabled`/`time_running` stay ≈ 0).
- When the NMI watchdog is enabled (`/proc/sys/kernel/nmi_watchdog` = 1), the
  kernel does not validate group schedulability at open time — it is validated
  lazily, and you only discover the failure at read time (see the BUGS section
  of `man 2 perf_event_open`). The failure is therefore silent.
- Each logical CPU exposes a fixed number of counters:
  - **General-purpose (GP) counters** — usable by almost any hardware event.
  - **Fixed counters** — dedicated to one specific event each (free to use,
    but only for that event).
- Some events have a **fixed-counter twin**; those do not consume a GP slot.
  Others (e.g. most cache events) can only use GP counters.
- If the group does fit but shares counters with other groups (many monitored
  cgroups), it is **multiplexed**: `time_running < time_enabled`. The events
  still count (the sensor normalizes by time), so this is expected behavior,
  not a failure.

### Root cause on this host

Host: **Intel Core i3-10110U** (Comet Lake, 2 cores / 4 threads with HT).

Per logical CPU the kernel exposes **4 GP + 3 fixed** counters. The NMI
watchdog is enabled and permanently occupies **1 GP counter**, leaving
**3 GP counters free** (plus 3 fixed).

The 6-event group required:

| Event | Encoding | Counter slot |
|---|---|---|
| `CPU_CLK_THREAD_UNHALTED:THREAD_P` | 0x003c | fixed 1 (free) |
| `INSTRUCTIONS_RETIRED` | 0x00c0 | fixed 0 (free) |
| `CPU_CLK_THREAD_UNHALTED:REF_P` | 0x013c | **GP** (no fixed twin) |
| `LLC_MISSES` | 0x412e | **GP** |
| `UOPS_RETIRED:ALL` | 0x01c2 | **GP** |
| `L2_RQSTS:MISS` | 0x3f24 | **GP** |

GP demand: **4** events → 4 GP needed, only **3 free** (4 − 1 watchdog)
→ the group can never fit → it never schedules → zero data.

The fixed-counter twins available on this PMU family (Skylake-derived,
kernel `intel_skl_event_constraints` in `arch/x86/events/intel/core.c`):

- fixed 0 = 0x00c0 → `INSTRUCTIONS_RETIRED`
- fixed 1 = 0x003c → `CPU_CLK_THREAD_UNHALTED:THREAD_P` (a.k.a. `cycles`)
- fixed 2 = 0x0300 → `UNHALTED_REFERENCE_CYCLES` (the **fixed twin of
  `REF_P`**; `REF_P` itself, 0x013c, has no fixed mapping)

### Evidence

- A 6-event group needing 3 GP + 3 fixed (perf's `{cycles,instructions,
  ref-cycles,branches,branch-misses,cache-misses}`) **counts** (multiplexed
  ~79%) → fits in 3 free GP.
- The probe's 6-event group (4 GP + 2 fixed) gets `time_running` of only
  13–151 µs per 2 s window → never scheduled.
- The 4-event group (2 GP + 2 fixed) counts with `time_enabled ==
  time_running` ≈ 878 ms per tick and billions of counted cycles/instructions,
  both natively (CSV output) and inside the docker deployment (mongodb
  output).

### Fix applied (config-only, no code change)

Removed `UOPS_RETIRED:ALL` and `L2_RQSTS:MISS` from the sensor's `core`
group, in `docker-compose.yaml` and `docker-compose-csv.yaml`:

```
CPU_CLK_THREAD_UNHALTED:REF_P   (GP)
CPU_CLK_THREAD_UNHALTED:THREAD_P (fixed 1)
LLC_MISSES                       (GP)
INSTRUCTIONS_RETIRED             (fixed 0)
```

2 GP + 2 fixed ≤ 3 GP free + 3 fixed → the group fits and counts.

### Proposed fixes (alternatives)

1. **(Applied)** Reduce the event set to the 4 events above. Recommended when
   the extra events (`UOPS_RETIRED:ALL`, `L2_RQSTS:MISS`) are not consumed by
   the formula.
2. **Keep all 6 events** by swapping `CPU_CLK_THREAD_UNHALTED:REF_P` →
   `UNHALTED_REFERENCE_CYCLES` (its fixed twin, 0x0300 → fixed 2). The group
   becomes 3 GP + 3 fixed and fits even with the watchdog running.
3. **Free a GP counter by disabling the NMI watchdog** (makes 4 GP free, so
   even the original 6-event group fits):
   ```bash
   echo 'kernel.nmi_watchdog=0' | sudo tee /etc/sysctl.d/90-nmi-watchdog.conf
   sudo sysctl -p /etc/sysctl.d/90-nmi-watchdog.conf
   ```
   Trade-off: loses kernel hardlockup detection. Recheck with
   `cat /proc/sys/kernel/nmi_watchdog` (should print `0`).

---

## How to find out which counters exist on your host (host-agnostic)

None of the following assumes a specific CPU; use the ones that apply on your
platform.

1. **hwpc-sensor startup log** (already tells you the PMU model and counter
   count):
   ```
   I: ... pmu: found skl 'Intel Skylake' having 84 events, 11 counters (8 general, 3 fixed)
   ```
   Example from this host. **Caveat:** libpfm reports the *static model
   table* (8 GP for the Skylake model), which can overstate what your specific
   CPU actually exposes — the i3-10110U exposes only **4 GP** per logical CPU
   (verified empirically). Treat the log line as a hint and always confirm
   with the empirical test below.

2. **NMI watchdog status** (does something permanently hold a counter?):
   ```bash
   cat /proc/sys/kernel/nmi_watchdog     # 0 = disabled, 1 = enabled (holds 1 GP counter)
   ```

3. **CPU topology and model**:
   ```bash
   lscpu                                   # cores, threads per core, model
   grep -m1 "model name" /proc/cpuinfo     # e.g. "Intel(R) Core(TM) i3-10110U"
   ```

4. **Available events** (names usable in `-e`):
   ```bash
   perf list
   ```

5. **Fixed-counter mappings for events of interest** (which events are
   "free"): use libpfm4 if installed, e.g.
   ```bash
   showevtinfo                       # search the event of interest
   # or
   python3 -m papi.cmd               # PAPI equivalent, if available
   ```
   Alternatively consult the kernel's constraint table for your PMU model
   (`arch/x86/events/intel/core.c`, `intel_*_event_constraints`), or the
   libpfm event definition files (e.g. `intel_skl_events.h`). The practical
   fallback is the empirical test below.

6. **Empirical group-feasibility test** (the decisive one — ground truth):
   ```bash
   sudo perf stat -e '{event1,event2,...}' -a -- sleep 2
   ```
   Read the result:
   - all events count **and** `time_enabled == time_running` → the group fits
     with no multiplexing;
   - `time_enabled > time_running` (but nonzero counts) → the group fits but
     is **multiplexed** with other groups (normal when monitoring many
     cgroups);
   - `time_running ≈ 0` (or `<not counted>`) → the group **never schedules**:
     it does not fit; reduce events or free counters (options above).

   To test cgroup-attached groups specifically:
   ```bash
   sudo perf stat -e '{cycles,instructions}' -G <cgroup> -a -- sleep 2
   ```

---

## How to plan your event selection

Choosing which events to monitor is **the user's decision** — this document
only gives you the information needed to make an informed one. To plan a
group for a given host, gather the following:

1. **What the consumer of the data actually needs.** List the events that are
   required (e.g. the SmartWatts formula consumes reference cycles, thread
   cycles, instructions, LLC misses — extra events like `UOPS_RETIRED` or
   `L2_RQSTS:MISS` may be optional). Every additional GP event reduces the
   counter budget.
2. **Which of the candidate events map to fixed counters** (they are free and
   do not consume GP slots) and which are GP-only.
3. **The GP budget** on your host:
   ```
   GP demand = (number of GP-only events) + (1 if nmi_watchdog is enabled)
   GP budget = number of GP counters per logical CPU (4 on this host)
   The group fits only if GP demand ≤ GP budget.
   ```
4. **Expected multiplexing.** When many cgroups are monitored (this host
   monitors ~190), groups share the GP counters and `time_running` will be
   lower than `time_enabled` (we observed ~50% multiplexing). This is normal;
   it is not a sign of failure. Zero `time_running` is the failure mode.
5. **Verify before deploying**: run the exact event group with `perf stat`
   (section above) and confirm it counts; then verify in the sensor output
   that `time_enabled`/`time_running` are sane for a busy target.

### Example budget calculation (this host)

| Configuration | GP events | Fixed events | GP demand (watchdog on) | Fits? |
|---|---|---|---|---|
| 6 events incl. `REF_P`, `UOPS_RETIRED:ALL`, `L2_RQSTS:MISS` | 4 | 2 | 5 | no |
| 6 events with `REF_P` → `UNHALTED_REFERENCE_CYCLES` | 3 | 3 | 4 | yes |
| 4 events (`REF_P`, `THREAD_P`, `LLC_MISSES`, `INSTRUCTIONS_RETIRED`) | 2 | 2 | 3 | yes |
| 4 events + watchdog disabled | 2 | 2 | 2 | yes |

---

## Issue 3 — Leftover `stress-ng.slice` cgroup freezes new stress-ng containers (validation scripts hang)

### Symptom

Running one measurement script after another (e.g. `validation/general.sh`,
`validation/chaos.sh`, `validation/per-core-freq-error.sh`, `smt.sh`) blocks
forever waiting on the stress-ng container's PID. The hang appears in the
`wait` on the backgrounded `docker run` wrapper (`stress-ng`):

- `general.sh`: `_wait_stressor_wrapper "$stress_ppid"` never returns
- `chaos.sh`: `_wait_workers` never returns
- `per-core-freq-error.sh`: `_wait_stressor` never returns

Additionally, the `stress-ng.slice` cgroup survives every experiment even
after all containers exited (`docker run --rm`).

### Root cause

The stress-ng wrapper (`smartwatts/stress-ng`) runs:

```bash
docker run --cgroup-parent=stress-ng.slice --rm ghcr.io/colinianking/stress-ng "$@"
```

With the systemd cgroup driver, docker/systemd remove only the container's own
`docker-<id>.scope` on exit; the parent `stress-ng.slice` cgroup is **never
removed**. Two consequences:

1. `stress-ng.slice` accumulates as a leftover (empty) cgroup after every run.
2. The next run's `_freeze_cgroups` freezes **every** top-level cgroup except
   `init.scope`/`system.slice`/`user.slice` — including the leftover
   `stress-ng.slice`. In cgroup v2 the freeze state propagates down the
   hierarchy (kernel `97a61369830a` "cgroup: freezer: fix frozen state
   inheritance"): a scope created under a frozen parent is born frozen, and
   fork() inside a frozen cgroup starts the task with `JOBCTL_TRAP_FREEZE`.
   The new stress-ng container therefore never gets scheduled, its `-t`
   timeout never fires, the container never exits, and the attached
   `docker run` client — which the scripts `wait` on — blocks forever.

A run that is hard-killed (SIGKILL) before `_thaw_cgroups` leaves the slice
frozen, so even scripts that do not freeze cgroups themselves
(`per-core-freq-error.sh`) hang on their next invocation. Ctrl-C does not
abort reliably either: the INT trap only runs `_cleanup_infer` and the script
keeps executing.

### Fix applied

- `common.sh`:
  - `_cleanup_stress_cgroup()` — thaws the `stress-ng.slice` tree, kills any
    stale processes still attached (orphaned containers from aborted runs;
    killing container PID 1 lets docker reap it via `--rm`), then removes the
    empty scopes and the slice bottom-up. Uses `sudo -n` so it never prompts
    from an EXIT trap after sudo credentials expire.
  - `_wait_stressor_wrapper <pid> <deadline_s>` — bounded replacement for the
    raw `wait` on docker-run wrapper PIDs: if the wrapper is still alive past
    the deadline it is killed and its container removed with
    `docker rm -f`, so the scripts can never block forever again.
- All scripts that freeze cgroups (`validation/{chaos,general}.sh`, `smt.sh`,
  `smartwatts/overhead.sh`, `overhead.sh`, `contention.sh`, `validation.sh`)
  now list `stress-ng.slice` in `ESSENTIAL_CGROUPS` so the freeze loop never
  touches it.
- Every collection run calls `_cleanup_stress_cgroup` right after `sudo -v`
  (before freezing) and again after `_thaw_cgroups` in teardown, so each run
  starts and ends with a clean `stress-ng.slice`.
- `validation/{chaos,general,per-core-freq-error}.sh`, `contention.sh` and
  `validation.sh` use `_wait_stressor_wrapper` for their stress-ng waits.

### Verification

1. Reproduce the leftover: `docker run --rm --cgroup-parent=stress-ng.slice
   busybox true` then `ls /sys/fs/cgroup/stress-ng.slice` — the slice exists.
2. Reproduce the hang mechanism: `echo 1 | sudo tee
   /sys/fs/cgroup/stress-ng.slice/cgroup.freeze` then
   `timeout 10 docker run --rm --cgroup-parent=stress-ng.slice busybox true` —
   the run blocks (exit 124).
3. `_cleanup_stress_cgroup` removes the slice; running two scripts
   back-to-back completes without hanging and leaves no `stress-ng.slice`.

---

## References

- Probe used during the investigation: `probe/perf_cgroup_probe.c`,
  `probe/experiment.sh`, logs in `probe/experiment-2026*.log`.
- Group scheduling rules and the lazy-validation BUGS note:
  `man 2 perf_event_open`.
- Fixed-counter constraints (Skylake family):
  `arch/x86/events/intel/core.c`, `intel_skl_event_constraints`; encodings in
  libpfm4 `intel_skl_events.h`.
- Deployment files touched (config-only fixes):
  - `/home/merzouka/code/projects/pfe/smartwatts/docker-compose.yaml`
  - `/home/merzouka/code/projects/pfe/smartwatts/docker-compose-csv.yaml`
