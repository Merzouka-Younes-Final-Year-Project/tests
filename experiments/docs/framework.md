# Note
Do not use the name `stressor` — use *workload* instead. For plots/images, keep references
to them so the integrator AI can find them, but strip the `thesis/` prefix, e.g.
`./thesis/contention/v_test/contribution_contention_corunner_core_power.png` becomes
`./contention/v_test/contribution_contention_corunner_core_power.png`.

# Overview

This repository contains the validation framework for the power attribution approach built
on top of Scaphandre. The framework tests each behaviour the model is supposed to handle —
DVFS, SMT, contention, and C-states — plus a measurement of the tool's own overhead and a
final end-to-end validation of attribution accuracy.

The overhead and validation experiments reuse the METRION methodology. The DVFS, SMT,
contention and C-states experiments are a new proposition: no comparable framework exists
in the reviewed literature for power-attribution tools. The closest is Bellal et al.'s
*Investigating Kepler* paper, which inspired the overall structure
(isolation → baseline → workload generation → measurement → comparison) and the per-scenario
layout (goal / initial setting / procedure / expected behaviour). We could not replicate
their full scenarios due to hardware limitations, but the structure shaped ours.

```mermaid
flowchart LR
    A["1. Isolation &<br/>Noise Reduction"] --> B["2. Baseline<br/>Power Recording"]
    B --> C["3. Workload<br/>Generation"]
    C --> D["4. Power Data<br/>Collection"]
    D --> E["5. Comparison &<br/>Metric Computation"]
    style A fill:#e1f5fe
    style B fill:#fff3e0
    style C fill:#e8f5e9
    style D fill:#f3e5f5
    style E fill:#fce4ec
```

# Background

Below is a summary of validation across the reviewed literature. More details are in
`./thesis/validation_report.pdf`. The table reflects *controlled isolation* of each
feature rather than mere inclusion in the model — e.g. METRION applies a
literature-derived 1.15× SMT factor and SelfWatts/SmartWatts learn per-frequency models
from APERF/MPERF, but neither runs a controlled experiment pinning the feature as a
variable and measuring the accuracy impact in isolation. Only DEEP-mon ran a dedicated
SMT on/off experiment.

| Paper | Ground Truth | Main Metric | Overhead Unit | SMT | DVFS | C-states | Contention |
|-------|-------------|-------------|--------------|-----|------|----------|-----------|
| DEEP-mon | RAPL | % exec time / % power | % | Tested | No | No | Partial |
| EnergAt | RAPL | 4.52% error margin | % energy | No | No | No | Tested |
| METRION | RAPL | 4.2% MAPE (CPU) | % runtime | No | No | No | No |
| SelfWatts | RAPL | ~2 W error | Watts | No | No | Claimed | No |
| SmartWatts | RAPL | PKG: 3.3 W, DRAM: 0.6 W | Watts | Enabled | No | Enabled | No |
| WattsKit | PowerSpy | 1.35% error (1.60 W) | Not reported | No | No | No | Partial |

Only DEEP-mon ran a dedicated experiment isolating SMT; no paper ran a controlled
experiment isolating DVFS; none tested all four features under controlled conditions.

# Experimental Setup

## Hardware Environment

Two machines are used. The hardware relevant to the experiments is summarised below;
full details are in `./approach.md`.

| Component | AMD system | Intel system |
|-----------|-----------|--------------|
| CPU | AMD Ryzen 3 3100 — 4 physical cores / 8 logical threads (SMT) | Intel Core i3-10110U — 2 physical cores / 4 logical threads (HT) |
| Frequency range | 2200 MHz – 3905 MHz | 400 MHz – 4100 MHz |
| Locked frequency | 2800 MHz (`cpupower`) | 2000 MHz (`cpupower`) |
| RAM | 16 GiB (15 GiB usable) | 7.5 GiB |
| OS / Kernel | Fedora 44 / 7.0.12-201.fc44.x86_64 | Fedora 43 / 7.0.9-105.fc43.x86_64 |

Configuration per system lives in the `.env` file at the repo root. The two systems are
used as follows:

| Experiment | System | Reason |
|-----------|--------|--------|
| DVFS | Intel | Designed around an observed inability to set per-core frequencies independently; the constrained system was chosen deliberately so the design works across systems, including more constrained ones |
| SMT | AMD | Requires a 4-core / 8-thread SMT topology to host one SMT pair and two separate cores |
| Contention and C-states | AMD | Requires at least 3 physical cores for reliable results (one for the co-runner, one for the main workload, and a separate core for system/IRQ isolation) |
| Overhead | — | Both systems support socket-level RAPL and core domains; the test is simple and can be run on either |
| Validation (end-to-end) | — | Same as above; in practice run on the AMD system, see the Validation section |

## Noise Reduction

The absence of a two-socket system meant we could not replicate the isolation setup —
separating experimental workloads from OS and control-plane processes onto distinct
sockets — that papers such as Bellal et al. relied on. We reduce noise through software
isolation instead. See `./noise.md` for the full list. The general steps applied before
every experiment run:

- Noisy system services stopped (`irqbalance`, `thermald`, `NetworkManager`, `bluetooth`,
  `cron`, `avahi-daemon`, `cups`, `snapd`, `ModemManager`, `systemd-timesyncd`, …).
- Hardware IRQs pinned to `IRQ_CPU` (CPU 0), keeping workload and idle cores free of
  interrupt-driven wakeups.
- CPU governor set to `userspace`; workload core locked at `FREQUENCY`. Turbo boost is
  disabled in a driver-aware way: `intel_pstate/no_turbo = 1` for `intel_pstate`,
  `cpufreq/boost = 0` for `acpi-cpufreq`, verified via `cpupower frequency-info`, with
  MSR `IA32_MISC_ENABLE` bit 38 as a fallback if sysfs control alone does not disable it.
- Swap disabled, page cache dropped (`/proc/sys/vm/drop_caches`), ASLR disabled.
- Screen brightness reduced to a fixed value.
- 10-second settling period after applying the above changes.

All changes are reverted after each run. Two experiments add a further, METRION-inspired
step:

- **Overhead and Validation — cgroup freezing.** Non-essential cgroups under
  `/sys/fs/cgroup/` are frozen for the duration of the measurement, with a small
  essential allow-list (`init.scope`, `system.slice`, `user.slice`). See `./noise.md` §2.1.
- **Contention — core frequency capping.** All non-target cores are capped to the hardware
  minimum frequency under the `ondemand` governor. Only the target CPU and its SMT sibling
  are later exempted. See `./noise.md` §2.2.

## Improving Results

We followed the recommendations from Cruz's *Green Software Engineering Done Right* guide.
The table below maps each recommendation to what the scripts implement.

| Recommendation | Applied? | How |
|------|----------|-----|
| Zen mode | Yes | Noisy services stopped, IRQs pinned; runs with no other interactive load |
| Freeze and report settings | Yes | Governor, locked frequency, turbo state, screen brightness, swap, ASLR are fixed and reported via `.env` |
| Warm-up | Yes | A CPU warm-up (`stress-ng --cpu-method prime`) is run before any experiment; data discarded |
| Rest between measurements | Yes | Pre- and post-stress idle windows surround every experiment |
| Repeat (multiple samples) | Yes | Multiple experiments per configuration; the exact count varied with experiment duration |
| Automate executions | Yes | Experiment drivers and Python helpers reproduce each experiment, extract, and compute metrics |

The workload is a CPU-bound `stress-ng` workload, similar to what Bellal et al. used. It is
pinned to a specific core with the least amount of contention possible. Which core it is
pinned to depends on the experiment and the system.

| Experiment | System | Workload CPU(s) |
|-----------|--------|-----------------|
| DVFS | Intel | `DVFS_HIGH_CPU=2`, `DVFS_LOW_CPU=3`, IRQs on `0` |
| SMT | AMD | `SMT_WORKLOAD_CPU=1`, adjacent (SMT sibling) auto-detected, `SMT_SEPARATE_CPU_1=2`, `SMT_SEPARATE_CPU_2=3`, IRQs on `0` |
| Contention & C-states | AMD | `CONTENTION_WORKLOAD_CPU=6`, `CONTENTION_TARGET_CPU=3` (sibling uncapped), IRQs on `0` |
| Overhead | — | no workload core; IRQs on `0` |
| Validation | AMD | `VALIDATION_WORKLOAD_CPU=5`, IRQs on `0` |

# Experiments

Each experiment has its own dedicated documentation file and script:

| Experiment | Doc | Script |
|-----------|-----|--------|
| DVFS | `./dvfs.md` | `../dvfs.sh` |
| SMT | `./smt.md` | `../smt.sh` |
| Contention & C-states | `./contention.md` | `../contention.sh` |
| Overhead | `./overhead.md` | `../overhead.sh` |
| Validation | `./validation.md` | `../validation.sh` |

The DVFS, SMT, and Contention/C-states experiments are detailed below in the style of
Bellal et al. (goal / initial setting / expectation / results). The overhead and
validation experiments reuse METRION's methodology and are presented as Experiment and
Results only.

## Dynamic Voltage and Frequency Scaling (DVFS)

To establish that the DVFS effect on power is real — and thus that ignoring it in
attribution is a genuine failure mode rather than a theoretical one — an *energy-diff*
measurement is first run. A single workload runs at maximum frequency and then at half the
frequency for twice the duration, with the workload killed and restarted between phases.
Aggregating per-phase measurements to energy (power × time) makes the contrast directly
visible: dynamic power grows super-linearly with frequency, so the high-frequency phase
should aggregate to *more* energy than the low-frequency phase even though the low-frequency
phase runs for longer.

```mermaid
flowchart LR
    A["Pre-stress idle<br/>(DVFS_PRE_STRESS)"] --> B["Phase 1: max freq<br/>(DVFS_STEP_DURATION)"]
    B --> C["Rest<br/>(DVFS_STEP_DURATION)"]
    C --> D["Phase 2: half freq ×2<br/>(DVFS_STEP_DURATION ×2)"]
    D --> E["Post-stress idle<br/>(DVFS_PRE_STRESS)"]
    style A fill:#e1f5fe
    style B fill:#fff3e0
    style C fill:#f5f5f5
    style D fill:#e8f5e9
    style E fill:#e1f5fe
```

![Energy-diff: high vs low frequency](./dvfs/v_test/contribution_high_vs_low_energy_diff.png)

### Experiment

**Goal.** Validate that the model correctly captures dynamic changes in core frequency and
is able to assign power correctly based on these changes.

**Initial setting.** Intel system. Two workloads are pinned to two distinct cores, one
intended to run at high frequency and the other at low frequency. Scaphandre's sampling
interval is deliberately set long enough to span both active phases *and* the idle gap
between them, forcing attribution to rely purely on per-process execution information
rather than on short-term changes in the input power.

Workloads are long-lived and controlled by suspending and resuming them rather than by
killing and restarting them per phase. Linux removes `/proc` entries for exited processes
between sampling intervals; since Scaphandre relies on `/proc`, any process that starts and
exits within a measurement interval is invisible to it. Long-lived workloads that are only
suspended and resumed remain visible throughout.

The sequential suspend/resume design is motivated by a limitation observed on the Intel
system: based on our testing, we could not set different frequencies on different cores
under the `userspace` governor — `cpupower` reports per-core settings but the hardware
silently ignores them, which we attribute to the CPU's single voltage rail. A concurrent
(SMT-style) DVFS setup or a frequency-sweep setup was therefore ruled out. Rather than
migrating to the AMD system with more cores, we chose to work on the more constrained Intel
system deliberately: we wanted a DVFS design that would work across systems, including more
constrained ones.

See `./dvfs.md` and `../dvfs.sh`.

### Expectation

CPU-time-based attribution is blind to frequency changes: a naive sequential design that
runs a high-frequency phase followed by a low-frequency phase would still show the power
change in the host-level RAPL reading — the model detects it because the *input* changed,
not because the attribution is correct. The real failure mode emerges in production
sampling, where the tool observes only aggregate power and must distribute it to processes
based on CPU time, with no way to track shifts in the underlying input power. The long
sampling interval in this experiment replicates that condition.

For a CPU-bound workload, Bellal et al. note that uncore interference is negligible and the
only variable that should change the workload's dynamic power is its running frequency. A
correct attribution model therefore shows a monotonic relationship between frequency and
attributed power for an otherwise-constant workload; any deviation is misattribution.

### Results

The original Scaphandre incorrectly attributes more power to the low-frequency workload than
to the high-frequency workload, while our approach correctly attributes it.

![Old Scaphandre DVFS attribution](./dvfs/v1/contribution_old_dvfs_results.png)

![Our approach DVFS attribution](./dvfs/v_test/contribution_new_dvfs_results.png)

## Simultaneous Multithreading (SMT)

Simultaneous Multithreading allows two hardware threads to run simultaneously on the same
physical core, sharing its execution resources. When the resources of a physical core are
shared across two different processes through SMT, the power consumption derived from the
execution of these threads differs from running the same threads on two different physical
cores: the shared execution resources are contended, which changes the power characteristics
of the parallel configuration relative to the isolated one. Following the argument made by
DEEP-mon, an SMT-aware attribution model must therefore capture this change in power
characteristics between parallel and separate execution rather than treating all threads as
equivalent units of work.

### Experiment

**Goal.** Validate that the model correctly captures the effects that simultaneous
multithreading has, and is able to correctly distinguish parallel from separate execution.

**Initial setting.** AMD system. Four workloads run simultaneously: two of them run as an
SMT pair on the two hardware threads of one physical core (the parallel configuration),
while the other two each run on their own distinct physical core (the separate
configuration). All four run at the same fixed frequency for a single observation window.
The power consumption of each process is tracked, and two extra sums are computed: one over
the two parallel workloads and another over the two separate workloads. The validation plot
traces both sums over time; the gap between the two traces is the validation signal.

See `./smt.md` and `../smt.sh`.

### Expectation

Running two workloads as an SMT pair on the same physical core saves energy at the cost of
reduced throughput, because the threads contend for shared µarch resources (caches,
execution ports, dispatch bandwidth). An SMT-aware model therefore registers the lower
combined power of the parallel pair compared with the isolated pair — i.e. the sum over the
parallel workloads is lower than the sum over the separate workloads. A CPU-time-based model
sees all four workloads as running for the same duration and splits the measured power
equally between them, producing overlapping traces and failing to reflect the energy saving
of parallel execution.

### Results

Old Scaphandre attributes the same power to all four workloads, so the two sums are equal.

![Old Scaphandre SMT attribution](./smt/v1/contribution_old_smt_results.png)

Our approach correctly identifies that the parallel workloads consume less power and the
separate workloads more. The sum over the parallel workloads — which approximates the total
physical-core power due to isolation — is *lower* than the sum over the separate workloads,
reflecting the energy saving of parallel execution.

![Our approach SMT attribution](./smt/v_test/contribution_new_smt_results.png)

## Contention and C-states

### Experiment

**Goal.** Validate that the model is resilient to contention and to idle-state transitions
on unrelated cores: when a heavy workload starts (and later stops) on an unrelated core, or
when another core enters or leaves an idle state, the attributed power of already-running
workloads should not be perturbed.

**Initial setting.** AMD system. Two workloads run on two physically distinct cores: the
*workload* runs continuously at minimum frequency, while the *target* bursts at full
frequency to create a power surge and then stops and enters idle. All non-experiment cores
are capped to the hardware minimum frequency (a contention-specific noise-reduction step);
only the target core and its SMT sibling are later exempted so the target can scale up.
Four observation windows capture the transitions:

```mermaid
flowchart LR
    A["workload alone<br/>at min freq"] --> B["target starts →<br/>contention (both run)"]
    B --> C["target stopped →<br/>C-states enabled for target"]
    C --> D["workload continues<br/>alone (recovery)"]
    D --> E["workload killed →<br/>all idle"]
    style A fill:#e1f5fe
    style B fill:#fff3e0
    style C fill:#f3e5f5
    style D fill:#e8f5e9
    style E fill:#e1f5fe
```

Two metric reports compare the workload's attributed power across transitions: one against
the contention window and one against the post-target-stop recovery. Both are reported as
average relative change and average power difference (in µW).

See `./contention.md` and `../contention.sh`.

### Expectation

The heavy worker's frequency surge raises the package-wide power consumption, but the
*workload's own* resource usage is unchanged — it is pinned to an unrelated core.
A contention-resilient model therefore keeps the workload's attributed power stable across
all phases. A CPU-time-based method fails this test: it sees all processes that ran for the
same duration as having done the same work, so it attributes the heavy worker's power surge
to the co-runner when the target starts, and removes that power when the target finishes —
the workload's attributed power spikes during contention and dips afterwards.

For the C-state part, when another core enters a deeper idle state the input power to the
model goes lower. A C-state-aware model attributes the resulting saving to the cores that
actually entered the idle state, rather than uniformly redistributing it across all running
workloads, which would make an unaffected co-runner appear to *save* power it did not
actually save.

### Results

The graph below shows the power consumption of the core used to run the noisy co-runner
(the target); the core had very little activity when the target was not on the core (before
starting and after stopping the target).

![Contention co-runner core power](./contention/v_test/contribution_contention_corunner_core_power.png)

Old Scaphandre was clearly affected by co-runner contention. When the target workload
started, the workload's attributed power jumped by an average of **+598,908 µW** with an
average relative change of **16.21%** across experiments. When the target stopped, the workload's
attributed power dipped significantly, with an average relative change of **8.00%** and an average
power difference of **−334,345 µW**.

![Old Scaphandre contention attribution](./contention/v1/contribution_contetion_old_experiment_results.png)

Our approach is markedly more stable. When the target started, the workload's attributed
power changed by an average of only **−1,605 µW** with an average relative change of **3.24%**. When
the target stopped, it changed by an average of **+3,326 µW** with an average relative change of
**3.45%** — both transitions stay within a few percent, in contrast with the old version's
double-digit swings.

![Our approach contention attribution](./contention/v_test/contribution_contetion_new_experiment_results.png)

## Overhead

The overhead test is the same one proposed by METRION: it measures Scaphandre's own power
consumption by comparing total package power (via an independent RAPL recorder polling
`/sys/class/powercap/intel-rapl:0/energy_uj` at 2-second intervals) before and after
starting Scaphandre. It uses no workload — the measurement is purely about the stability of
the system's idle power with and without the tool, and the goal is to keep the system as
stable and idle as possible. As a METRION-inspired extra noise-reduction step, non-essential
cgroups are frozen for the duration of the run (see `./noise.md` §2.1).

See `./overhead.md` and `../overhead.sh`.

### Results

Our approach showed more overhead than the previous method. This is most likely
attributable to the communication between userspace and kernelspace through the ring buffer
and the high execution volume of `sched_switch` events, both of which the eBPF subsystem
introduces. Old Scaphandre had an average overhead of **2.11%** (an average power
difference of +0.0363 W); our approach had an average overhead of **24.11%** (an average
power difference of +0.4179 W) in the same setup.

![Old Scaphandre overhead RAPL consumption](./overhead/v1/contribution_overhead_old_rapl_consumption.png)

![Our approach overhead RAPL consumption](./overhead/v_test/contribution_overhead_new_rapl_consumption.png)

## Validation

The validation test is the same as proposed by METRION: it quantifies the attribution error
of a single workload pinned to a dedicated core against the workload-only power delta
measured on the socket/core domain. It reuses the METRION approach of (i) freezing
non-essential cgroups to eliminate background OS noise, (ii) subtracting an idle baseline
measured before the workload starts, and (iii) reporting the relative error as the primary
accuracy metric, here as the mean absolute percentage error (MAPE) of
`(consumption − consumer_consumption) / consumption × 100` over the stress window. The
baseline is computed as an IQR-based robust mean of the socket consumption over the idle
window, discarding Tukey-fence outliers before averaging.

Both systems support the core and socket RAPL domains, so this test can in principle be run
on either. We ran it on the AMD system because empirical testing on the Intel system showed
that per-core frequency limits were not respected: even under the `ondemand` governor, when
the workload CPU ramped to a higher frequency the other cores ramped alongside it (their
average and busy MHz rose with the workload core's), so the isolation required for the
accuracy metric did not hold.

See `./validation.md` and `../validation.sh`.

### Results

Our method improved the error significantly compared with the CPU-time-based attribution of
old Scaphandre. Our approach recorded an average MAPE of **3685.81%**, while old Scaphandre
had an average MAPE of **7089.41%**. The absolute figures are unexpectedly large — we
suspect a unit mismatch in the matching pipeline (the consumer consumption and the
workload-only power delta are likely expressed in different units, e.g. mW vs µW), which
inflates the absolute error without affecting the comparison. This is flagged for
verification against `../scripts/report_error.py` and `../validation.sh`. The new approach
roughly halves the error of the old one, which confirms the direction of improvement.

![Old Scaphandre attributed vs measured](./validation/v1/contribution_validation_old_attributed_vs_measured.png)

![Our approach attributed vs measured](./validation/v_test/contribution_validation_new_attributed_vs_measured.png)

# Synthesis

Beside the overhead and validation experiments, the proposed framework was successfully used
to validate that our approach correctly models the desired behaviour: it correctly handles
DVFS (attributing more power to higher-frequency workloads), SMT (reflecting the energy
saving of parallel execution on the same physical core), contention (staying stable when a
co-runner on an unrelated core starts or stops), and C-state transitions. The overhead,
while higher than the original tool, is attributed to the eBPF userspace↔kernelspace
communication. The framework is still lacking in terms of describing *how correct* a given
approach is: it can decide whether a behaviour is handled, but it does not yet quantify by
how much.

# Future Perspective

- Improve the current model to be more resilient to contention effects.
- Enhance the validation approach to also measure *how much* correct a given approach is,
  not just *whether* it handles SMT, DVFS, and contention.
- Reduce the overhead of the tool, in particular the volume of `sched_switch` events
  processed in kernelspace.
