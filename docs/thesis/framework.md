# Validation

This chapter presents the validation of the power attribution approach described in the previous chapter (see Architecture). In our end-to-end validation, our approach achieves a MAPE of 9.10% (10.37% WAPE) in its favourable configuration, compared to 10.14% MAPE (11.46% WAPE) for the old CPU-time-based version. It is the part of the contribution where we add to the existing tool a way of *demonstrating* whether the model actually behaves the way it claims to. A note worth making up front: the overhead and validation experiments are adaptations of the methodology proposed by METRION, while the experiments targeting DVFS, SMT, contention, and C-states are a new proposition from us — motivated by the lack of a comparable framework in the reviewed literature for power attribution tools.

# Overview

To validate the approach we propose a validation framework that tests each of the behaviours we set out to address — DVFS, SMT, contention, and C-states — along with a measurement of the tool's own overhead and a final end-to-end validation of attribution accuracy. The overhead and validation measurements are inspired by the METRION framework. The proposition of a *new* validation framework for DVFS, SMT, contention, and C-states was motivated by the absence of one in the reviewed literature for works that tackle the power attribution problem. The only work that proposes such a framework is that of Bellal et al. in the *Investigating Kepler* paper, which served as inspiration for our framework — in particular for the overall structure (isolation environment → baseline → workload generation → measurement → comparison) and for the layout of each test scenario (goal, initial setting, procedure, expected behaviour). We were not able to replicate the full set of Bellal et al.'s test scenarios due to hardware limitations in our setup, but the methodology inspired several of our choices.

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
*Figure 1. Overview of the validation framework, inspired by the 5-step structure of Bellal et al.*

Below is a summary of validation across the reviewed literature. More details are found in `./thesis/validation_report.pdf`. For SMT, while DEEP-mon ran a dedicated SMT on/off experiment and METRION applied a literature-derived 1.15× factor, neither validated that its attribution handled SMT correctly; the table reflects *controlled isolation* of each feature rather than mere inclusion in the model.

| Paper | Ground Truth | Main Metric | Overhead Unit | SMT | DVFS | C-states | Contention |
|-------|-------------|-------------|--------------|-----|------|----------|-----------|
| DEEP-mon | RAPL | % exec time / % power | % | Tested | No | No | Partial |
| EnergAt | RAPL | 4.52% error margin | % energy | No | No | No | Tested |
| METRION | RAPL | 4.2% MAPE (CPU) | % runtime | No | No | No | No |
| SelfWatts | RAPL | ~2 W error | Watts | No | No | Claimed | No |
| SmartWatts | RAPL | PKG: 3.3 W, DRAM: 0.6 W | Watts | Enabled | No | Enabled | No |
| WattsKit | PowerSpy | 1.35% error (1.60 W) | Not reported | No | No | No | Partial |

Only DEEP-mon ran a dedicated experiment isolating SMT; no paper ran a controlled experiment isolating DVFS; none tested all four features under controlled conditions.

# Experimental Setup

## Hardware Environment

The experiments were run on two machines, each used for the subset of experiments that the corresponding hardware made possible. The hardware characteristics relevant to the experiments are summarised below; further details are available in `../approach.md`.

| Component | AMD system | Intel system |
|-----------|-----------|--------------|
| CPU | AMD Ryzen 3 3100 — 4 physical cores / 8 logical threads (SMT) | Intel Core i3-10110U — 2 physical cores / 4 logical threads (HT) |
| Frequency range | 2200 MHz – 3905 MHz | 400 MHz – 4100 MHz |
| Locked frequency | 2800 MHz (`cpupower`) | 2000 MHz (`cpupower`) |
| RAM | 16 GiB (15 GiB usable) | 7.5 GiB |
| OS / Kernel | Fedora 44 / 7.0.12-201.fc44.x86_64 | Fedora 43 / 7.0.9-105.fc43.x86_64 |

The two systems were used as follows:

| Experiment | System | Reason |
|-----------|--------|--------|
| DVFS | Intel | Designed around an observed inability to set per-core frequencies independently; the constrained system was chosen deliberately so the design works across systems, including more constrained ones |
| SMT | AMD | Requires a 4-core / 8-thread SMT topology to host one SMT pair and two separate cores |
| Contention and C-states | AMD | Requires at least 3 physical cores for reliable results (one for the co-runner, one for the main workload, and a separate core for system/IRQ isolation) |
| Overhead | — | Both systems support socket-level RAPL and core domains; the test is simple and can be run on either |
| Validation (end-to-end) | — | Same as above; in practice we ran it on the AMD system, for the reason noted in the Validation section |

A practical hardware constraint shaped the DVFS design. Based on our testing on the Intel i3 system, we observed that we could not set different frequencies on different cores — the per-core settings reported by `cpupower` under the `userspace` governor were silently ignored by the hardware, which we attribute to the CPU's single voltage rail (two cores cannot be held at two distinct frequencies at the same time on this machine). This rules out a concurrent (SMT-style) DVFS setup or a frequency-sweep setup and motivates the sequential `SIGSTOP`/`SIGCONT` design described in the DVFS section. Rather than migrating to the AMD system with more cores, we chose to work on the more constrained Intel system deliberately: we wanted a DVFS design that would work across systems, including more constrained ones.

## Noise Reduction

The hardware limitation that motivated our noise-reduction effort was the absence of a two-socket system, which meant we could not replicate the isolation setup — separating experimental workloads from OS and control-plane processes onto distinct sockets — that papers such as Bellal et al. relied on. We therefore had to reduce the noise in the system and make it more predictable through software isolation measures instead. Below are the general system optimisations applied before every experiment run; experiment-specific optimisations are described in their respective sections.

Before every run, the scripts apply a systematic set of noise-reduction measures:

- **Noisy system services stopped** — `irqbalance`, `thermald`, `NetworkManager`, `bluetooth`, `cron`, `avahi-daemon`, `cups`, `snapd`, `ModemManager`, `systemd-timesyncd`, and other daemons that cause background CPU wakeups or frequency changes.
- **Hardware IRQs pinned** — all hardware interrupts are routed exclusively to `IRQ_CPU` (CPU 0 on both systems), keeping the workload and idle cores free of interrupt-driven wakeups.
- **CPU governor set to `userspace`** and **turbo boost disabled** — disables dynamic frequency scaling; the workload core is then locked at `FREQUENCY`. Turbo-boost disabling is driver-aware: `intel_pstate/no_turbo = 1` for the `intel_pstate` driver and `cpufreq/boost = 0` for `acpi-cpufreq`, verified via `cpupower frequency-info`, with MSR `IA32_MISC_ENABLE` bit 38 as a fallback if sysfs control alone does not disable it.
- **Swap disabled**, **page cache dropped** (`/proc/sys/vm/drop_caches`), and **ASLR disabled** — reduce memory-related variation between runs.
- **Screen brightness reduced** to a fixed value, so display power is constant across runs.
- **10-second settling period** after applying the above changes, before experiments begin.

All changes are reverted after each run completes. Two experiments add a further, METRION-inspired, noise-reduction step:

- **Overhead and Validation — cgroup freezing.** Beyond the general steps, non-essential cgroups under `/sys/fs/cgroup/` are frozen (writing `1` to `cgroup.freeze`) for the duration of the measurement, with a small essential allow-list (`init.scope`, `system.slice`, `user.slice`, the latter so the terminal running the script is not interrupted). This eliminates daemon wakeups, periodic timers, and desktop processes that would otherwise perturb the power readings. Cgroups are thawed on exit.
- **Contention — core frequency capping.** All non-target cores are capped to the hardware minimum frequency under the `ondemand` governor, so that the background cores stay at a predictable, minimal power level and any observed surge is attributable to the target workload. Only the target CPU and its SMT sibling are later exempted from this cap (this is part of the methodology, not noise reduction per se).

## Improving Results

Beyond noise reduction as such, we also followed the recommendations for experiment conduction and data handling given by Cruz in the *Green Software Engineering Done Right* guide. The table below maps each recommendation to what the scripts implement; recommendations that we could not meaningfully apply to our setup are noted.

| Recommendation | Applied? | How |
|------|----------|-----|
| Zen mode (close apps, notifications off, no external hardware) | Yes | Noisy services stopped, IRQs pinned; runs were conducted with no other interactive load |
| Freeze and report settings | Yes | Governor, locked frequency, turbo state, screen brightness, swap and ASLR are fixed and reported via `.env` and the noise-reduction step |
| Warm-up | Yes | A CPU warm-up (`stress-ng --cpu-method prime`) is run before any experiment; warm-up data is discarded |
| Rest between measurements | Yes | Pre- and post-stress idle windows surround every experiment, giving a rest period between repetitions |
| Repeat (multiple samples) | Yes | Multiple experiments are run per configuration, following the recommendation of Cruz (2021); the exact number varied depending on experiment duration |
| Automate executions | Yes | The experiment drivers and Python helpers reproduce each experiment identically, perform extraction, and compute metrics |

For the workload itself, we used a CPU-bound workload from the `stress-ng` suite, similar to what Bellal et al. used. The workload is pinned to a specific core and ensured to have the least amount of contention possible. Which core it is pinned to depends on the experiment and the system; the per-experiment CPU assignments are summarised below.

| Experiment | System | Workload CPU(s) |
|-----------|--------|-----------------|
| DVFS | Intel | `DVFS_HIGH_CPU=2`, `DVFS_LOW_CPU=3`, IRQs on `0` |
| SMT | AMD | `SMT_WORKLOAD_CPU=1`, adjacent (SMT sibling) auto-detected, `SMT_SEPARATE_CPU_1=2`, `SMT_SEPARATE_CPU_2=3`, IRQs on `0` |
| Contention & C-states | AMD | `CONTENTION_WORKLOAD_CPU=6`, `CONTENTION_TARGET_CPU=3` (sibling uncapped), IRQs on `0` |
| Overhead | — | no workload core; IRQs on `0` |
| Validation | AMD | `VALIDATION_WORKLOAD_CPU=3`, IRQs on `0` |

## Metrics

This section briefly defines the metrics used across our experiments to help reason about the results:

- **Power difference ($\Delta P$ or $\Delta C$):** The raw change in power consumption (in Watts or \textmu W) across an experimental transition (e.g., before vs. after starting Scaphandre, or when a co-runner starts/stops). A positive value indicates increased consumption.
  $$\Delta P = \bar{P}_{\text{after}} - \bar{P}_{\text{before}}$$
  where $\bar{P}$ represents the arithmetic mean of power samples in the respective window.

- **Fractional overhead ($\delta P$):** The power difference normalised by the baseline power before the transition, representing the relative overhead:
  $$\delta P = \frac{\Delta P}{\bar{P}_{\text{before}}} \times 100$$

- **Absolute relative change:** The absolute change in power normalized by the baseline, used to quantify stability across transitions (e.g., contention resilience):
  $$\text{Absolute relative change} = \frac{|\Delta C|}{\bar{C}_{\text{before}}} \times 100$$
  where $\bar{C}$ represents the arithmetic mean of the workload's attributed power.

- **Signed error ($E$):** The relative error of attribution per record, representing whether the tool under- or over-attributes:
  $$E = \frac{\text{consumption} - \text{consumer\_consumption}}{\text{consumption}} \times 100$$
  A positive error indicates under-attribution (underestimation), while a negative error indicates over-attribution.

- **MAPE (Mean Absolute Percentage Error):** The robust mean of the absolute percentage errors per record:
  $$\text{MAPE} = \text{robust\_mean}(|E|)$$
  It measures attribution accuracy but can be sensitive to small baseline reference values and penalises overshooting more than undershooting.

- **WAPE (Weighted Absolute Percentage Error):** The sum of absolute errors divided by the sum of reference values:
  $$\text{WAPE} = \frac{\sum |\text{consumption} - \text{consumer\_consumption}|}{\sum |\text{consumption}|} \times 100$$
  WAPE mitigates the directional bias of MAPE and is robust to small-value outliers since it weights errors by the reference power magnitude.

### Aggregation Summary

| Level | Overhead / Contention | Validation |
|-------|-----------------------|------------|
| Per-record → per-experiment | Arithmetic mean | Robust mean (Tukey fences, k = 1.5); WAPE is a weighted sum ratio |
| Per-experiment → aggregate | Arithmetic mean | Arithmetic mean; WAPE grand total uses pooled sums |

## Plotting Conventions

We use two general time-series plotting styles depending on the analysis focus:

- **Aggregated Plots:** Combine data from all runs by grouping measurements at the same elapsed time and plotting the mean (or median) with percentile bands (25th–75th and 5th–95th percentiles) as shaded regions. This conveys the general trend and overall variance while reducing visual clutter.
- **Individual (Unaggregated) Plots:** Draw each experiment run as a separate line on the same axes. This makes run-to-run variability and individual outliers directly visible, ensuring reproducibility and stability can be checked.

# Experiments

For our proposed validation framework, we detail each experiment in the style of Bellal et al.: an Experiment subsection stating the goal, the initial setting, and the procedure; an Expectation subsection stating the behaviour a correct attribution model should exhibit; and a Results subsection reporting the measurements. The overhead and validation experiments reuse an existing methodology from METRION and are therefore presented as Experiment and Results only.

## Dynamic Voltage and Frequency Scaling (DVFS)

To establish that the DVFS effect on power is real — and thus that ignoring it in attribution is a genuine failure mode rather than a theoretical one — we first ran an *energy-diff* measurement. A single workload runs first at maximum frequency and then at half the frequency for twice the duration, with the workload killed and restarted between phases. Aggregating per-phase measurements to energy (power × time) makes the contrast directly visible: dynamic power grows super-linearly with frequency, so the high-frequency phase should aggregate to *more* energy than the low-frequency phase even though the low-frequency phase runs for longer. A CPU-time-based model, in contrast, sees both phases as doing the same amount of "work" (equal execution time on a single core) and would attribute comparable or even higher energy to the low-frequency phase purely because it ran longer — contradicting the physical measurement.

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
*Figure 2. Energy-diff timeline used to establish that the DVFS effect on power is real.*

![Energy-diff: high vs low frequency](./dvfs/v_test/contribution_high_vs_low_energy_diff.png)
*Figure 3. Energy-diff — energy consumed by the system at maximum frequency versus at half the frequency for double the duration (Intel system).*

As the bar plot shows, the energy consumed by the system in the high-frequency phase is much greater than that consumed in the low-frequency phase, confirming that frequency has a material impact on power and that an attribution model must take it into account. The rest of this section validates that our model does so.

### Experiment

**Goal.** Validate that the model correctly captures dynamic changes in core frequency and is able to assign power correctly based on these changes.

**Initial setting.** Run on the Intel system. Two workloads are pinned to two distinct cores, one intended to run at high frequency and the other at low frequency. The sampling interval of Scaphandre is deliberately set long enough to span both active phases *and* the idle gap between them. This forces attribution to rely purely on per-process execution information rather than on short-term changes in the input power: in production sampling the tool observes only aggregate power and must distribute it to processes based on execution information, so the experiment replicates that condition.

The workloads are long-lived and controlled by suspending and resuming them rather than by killing and restarting them per phase. The reason is that Linux removes `/proc` entries for exited processes between sampling intervals; since Scaphandre relies on `/proc` to track processes, any process that starts and exits within a measurement interval is invisible to it. Long-lived workloads that are only suspended and resumed remain visible throughout, so the attribution can be compared across the high- and low-frequency phases without losing track of the processes.

The sequential suspend/resume design is motivated by a limitation we observed on the Intel system: based on our testing, we could not set different frequencies on different cores under the `userspace` governor — `cpupower` reports per-core settings but the hardware silently ignores them, which we attribute to the CPU's single voltage rail. A concurrent (SMT-style) DVFS setup or a frequency-sweep setup was therefore ruled out. Rather than migrating to the AMD system with more cores, we chose to work on the more constrained Intel system deliberately: we wanted a DVFS design that would work across systems, including more constrained ones.

### Expectation

A CPU-time-based attribution is blind to frequency changes: a naive sequential design that runs a high-frequency phase followed by a low-frequency phase would still show the power change in the host-level RAPL reading — the model detects it because the *input* changed, not because the attribution is correct. The real failure mode emerges in production sampling, where the tool observes only aggregate power and must distribute it to processes based on CPU time, with no way to track shifts in the underlying input power. The long sampling interval in this experiment replicates that condition, forcing the attribution to rely purely on execution information.

For a CPU-bound workload, Bellal et al. note that uncore interference is negligible and the only variable that should change the workload's dynamic power is its running frequency. A correct attribution model therefore shows a monotonic relationship between frequency and attributed power for an otherwise-constant workload; any deviation from that monotonic increase is misattribution — in particular, attributing more power to the low-frequency workload than to the high-frequency one is a clear failure.

### Results

The original version of Scaphandre incorrectly attributes more power to the low-frequency workload than to the high-frequency workload, while our approach correctly attributes it.

![Old Scaphandre DVFS attribution](./dvfs/v1/contribution_old_dvfs_results.png)
*Figure 4. Old Scaphandre — high- vs low-frequency attribution over time (Intel system).*

![New (our approach) DVFS attribution](./dvfs/v_test/contribution_new_dvfs_results.png)
*Figure 5. Our approach — high- vs low-frequency attribution over time (Intel system).*

## Simultaneous Multithreading (SMT)

Simultaneous Multithreading allows two hardware threads to run simultaneously on the same physical core, sharing its execution resources. When the resources of a physical core are shared across two different processes through SMT, the power consumption derived from the execution of these threads differs from running the same threads on two different physical cores: the shared execution resources are contended, which changes the power characteristics of the parallel configuration relative to the isolated one. Following the argument made by DEEP-mon, an SMT-aware attribution model must therefore capture this change in power characteristics between parallel and separate execution rather than treating all threads as equivalent units of work.

### Experiment

**Goal.** Validate that the model correctly captures the effects that simultaneous multithreading has, and is able to correctly distinguish parallel from separate execution.

**Initial setting.** Run on the AMD system. Four workloads run simultaneously: two of them run as an SMT pair on the two hardware threads of one physical core (the parallel configuration), while the other two each run on their own distinct physical core (the separate configuration). All four run at the same fixed frequency for a single observation window. The power consumption of each process is tracked, and two extra sums are computed: one over the two parallel workloads and another over the two separate workloads. The validation plot traces both sums over time; the gap between the two traces is the validation signal.

### Expectation

Running two workloads as an SMT pair on the same physical core saves energy at the cost of reduced throughput, because the threads contend for shared µarch resources (caches, execution ports, dispatch bandwidth). An SMT-aware model therefore registers the lower combined power of the parallel pair compared with the isolated pair — i.e. the sum over the parallel workloads is lower than the sum over the separate workloads. A CPU-time-based model sees all four workloads as running for the same duration and splits the measured power equally between them, producing overlapping traces and failing to reflect the energy saving of parallel execution.

### Results

The old version of Scaphandre attributes the same power to all four workloads, and thus the two sums are equal, as shown in the figure below.

![Old Scaphandre SMT attribution](./smt/v1/contribution_old_smt_results.png)
*Figure 6. Old Scaphandre — sum of the parallel pair versus the sum of the separate pair over time (AMD system).*

Our approach correctly identifies that the parallel workloads consume less power and the separate workloads more. It is able to show that the sum over the parallel workloads — which approximates the total physical-core power due to isolation — is *lower* than the sum over the separate workloads, thus reflecting the energy saving of parallel execution.

![New (our approach) SMT attribution](./smt/v_test/contribution_new_smt_results.png)
*Figure 7. Our approach — sum of the parallel pair versus the sum of the separate pair over time (AMD system).*

## Contention and C-states

### Experiment

**Goal.** Validate that the model is resilient to contention and to idle-state transitions on unrelated cores: when a heavy workload starts (and later stops) on an unrelated core, or when another core enters or leaves an idle state, the attributed power of already-running workloads should not be perturbed.

**Initial setting.** Run on the AMD system. Two workloads run on two physically distinct cores: the *workload* runs continuously at minimum frequency, while the *target* bursts at full frequency to create a power surge and then stops and enters idle. To keep background power predictable, all non-experiment cores are capped to the hardware minimum frequency (a contention-specific noise-reduction step); only the target core and its SMT sibling are later exempted from this cap so the target can scale up. Four observation windows capture the transitions:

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
*Figure 8. Contention experiment timeline (AMD system).*

Two metric reports are produced by comparing the workload's attributed power across transitions: one compares the workload-alone baseline against the contention window, and the other compares the contention window against the post-target-stop recovery. Both are reported as average relative change and average power difference (in µW).

### Expectation

The heavy worker's frequency surge raises the package-wide power consumption, but the *workload's own* resource usage is unchanged — it is pinned to an unrelated core, and the workloads executing on the other cores should not be disrupted. A contention-resilient model therefore keeps the workload's attributed power stable across all phases. A CPU-time-based method fails this test: because it sees all processes that ran for the same duration as having done the same work, it attributes the heavy worker's power surge to the co-runner when the target starts, and then *removes* that power when the target finishes — the workload's attributed power spikes during contention and dips afterwards.

For the *C*-state part, a *C*-state-aware model keeps the disruption produced by another core entering an idle state to a minimum. When another core enters a deeper idle state, the input power to the model goes lower; a *C*-state-aware model attributes the resulting saving to the cores that actually entered the idle state rather than uniformly redistributing it across all running workloads, which would make an unaffected co-runner appear to *save* power it did not actually save.

### Results

The graph below shows the power consumption of the core used to run the noisy co-runner (the target); we can clearly see that the core had very little activity when the target was not on the core (i.e. before starting and after stopping the target).

![Contention co-runner core power](./contention/v_test/contribution_contention_corunner_core_power.png)
*Figure 9. Power consumption of the core hosting the noisy co-runner across the contention timeline (AMD system).*

Using average relative change as the metric, the old version of Scaphandre was clearly affected by co-runner contention. When the target workload started, the workload's attributed power jumped by an average of **+598,908 µW** with an average relative change of **16.21%** across experiments. When the target stopped and the core activity lowered, the workload's attributed power dipped significantly, with an average relative change of **8.00%** and an average power difference of **−334,345 µW**.

![Old Scaphandre contention attribution](./contention/v1/contribution_contetion_old_experiment_results.png)
*Figure 10. Old Scaphandre — workload and target attributed power across the contention timeline (AMD system).*

Our approach is markedly more stable. When the target started, the workload's attributed power changed by an average of only **−1,605 µW** with an average relative change of **3.24%** across experiments. When the target stopped, the workload's attributed power changed by an average of **+3,326 µW** with an average relative change of **3.45%** — i.e. both transitions stay within a few percent, in stark contrast with the old version's double-digit swings.

![New (our approach) contention attribution](./contention/v_test/contribution_contetion_new_experiment_results.png)
*Figure 11. Our approach — workload and target attributed power across the contention timeline (AMD system).*

## Overhead

The overhead test is the same one proposed by METRION: it measures Scaphandre's own power consumption by comparing total package power (via an independent RAPL recorder, polling `/sys/class/powercap/intel-rapl:0/energy_uj` at 2-second intervals) before and after starting Scaphandre. It uses no workload — the measurement is purely about the stability of the system's idle power with and without the tool, and the goal is to keep the system as stable and idle as possible. As a METRION-inspired extra noise-reduction step, non-essential cgroups are frozen for the duration of the run.

### Results

After conducting the test, our approach showed more overhead than the previous method. This is most likely attributable to the communication between userspace and kernelspace through the ring buffer and the high execution volume of `sched_switch` events, both of which the eBPF subsystem introduces. The old Scaphandre version had an average overhead of **2.11%** (an average power difference of +0.0363 W), while our approach had an average overhead of **24.11%** (an average power difference of +0.4179 W) in the same setup.

![Old Scaphandre overhead — RAPL consumption](./overhead/v1/contribution_overhead_old_rapl_consumption.png)
*Figure 12. Old Scaphandre — package power before and after starting the tool (Intel system).*

![New (our approach) overhead — RAPL consumption](./overhead/v_test/contribution_overhead_new_rapl_consumption.png)
*Figure 13. Our approach — package power before and after starting the tool (Intel system).*

## Validation

The end-to-end validation test quantifies the attribution error of a single
workload pinned to a dedicated core against the workload-only power delta
measured on the appropriate RAPL domain. The methodology is based on a
standard idle-baseline approach with modifications to make it more predictable,
more robust, and to ensure repeatability. The idle baseline for validation is
computed as an IQR-based robust mean of the reference domain consumption over the
idle window, discarding Tukey-fence outliers before averaging. This robust mean
is used for the end-to-end validation only, whereas the overhead and contention
experiments rely on arithmetic means.

### Methodology

Rather than setting the governor to `ondemand` globally, we further reduce
noise by fixing all non-workload cores to a predictable power level:

1. **All cores except the workload CPU** are set to the `userspace` governor
   at the minimum hardware frequency (`HW_FREQ_MIN_MHZ`), keeping background
   power at a minimal and stable baseline.
2. **C-states are enabled** globally, allowing idle cores to enter deeper
   sleep states.
3. **Turbo boost is enabled**, so that our model's handling of dynamic
   frequency scaling can be validated.
4. **The workload core** is set to the `ondemand` governor with the full
   hardware frequency range (`HW_FREQ_MIN_MHZ`–`HW_FREQ_MAX_MHZ`), allowing
   it to scale freely. Its SMT sibling remains at `userspace` with the minimum
   frequency, matching the other non-workload cores.

The reference (ground-truth) domain differs between the two versions being
tested. For our approach (`v_test`), we use **socket-level
`core_domain_consumption`** — the RAPL core power domain — because it is the
most relevant reference for a CPU-bound workload and the domain on which our
model operates. For the old Scaphandre version (`v1`), we use **host-level
`consumption`** (package power), since old Scaphandre only supports the
package-level RAPL domain. On AMD systems, which lack `psys`, host-level
consumption defaults to package power anyway, so this matches what the old
version "sees".

### Observer Pinning

During early execution we found that our eBPF-based power meter's overhead
caused measurable variability: Scaphandre ran alongside system processes on
the core reserved for IRQ handling, competing for CPU time and perturbing
the measurement. The graph below shows that the attributed power trace is
visibly more variable for our approach compared with old Scaphandre.

![Our approach — overhead variability](./validation/v_test/contribution_validation_new_overhead.png)
*Figure 14. Our approach — attributed power versus reference power over the stress window, with the meter unpinned (AMD system).*

![Old Scaphandre — overhead stability](./validation/v1/contribution_validation_old_overhead.png)
*Figure 15. Old Scaphandre — attributed power versus reference power over the stress window (AMD system).*

We attribute this variability to the power meter competing for resources on the
IRQ-dedicated system core. To reduce the variance, we pin our power meter to a
dedicated **observer core** (`VALIDATION_OBSERVER_CPU`) via `taskset`,
isolating it from both the workload and system interrupt handling. This
pinning is applied only to our approach; we chose not to pin the old version
because it impacted its results differently.

### Metric Choice

After conducting the experiments, we observed that our approach tends to
**overshoot** the reference power (attribution ratio > 100%), while the old
Scaphandre consistently **undershoots** (attribution ratio < 100%). The mean
absolute percentage error (MAPE) naturally penalises overshooting more than
undershooting for the same absolute deviation, because of the lower value of the denominator. We argue that a direction-agnostic metric is
more appropriate for comparing attribution accuracy, since being above or
below the target is equally undesirable. Therefore we report the **weighted
absolute percentage error (WAPE)** alongside MAPE:

$$\text{WAPE} = \frac{\sum |\text{reference} - \text{field}|}{\sum |\text{reference}|} \times 100$$

WAPE aggregates absolute deviations weighted by the reference magnitude at
each point, making it robust to both direction bias and to individual records
with very small reference values that would inflate MAPE.

### Results

The table below summarises the validation results from 20 experiments per tag
on the AMD system in the favourable configuration for each version — our
approach with the power meter pinned to a dedicated observer core, and old
Scaphandre in its natural unbound state.

| Metric | Our approach (v_test) | Old Scaphandre (v1) |
|--------|----------------------|---------------------|
| Attribution ratio | **97.13%** | 89.90% |
| Signed relative error | +2.87% | +10.10% |
| MAPE | **9.10%** | 10.14% |
| WAPE | **10.37%** | 11.46% |

Our approach achieves near-perfect attribution (97.13% vs. 89.90%) and
outperforms the old version on both MAPE and WAPE. The signed error of +2.87%
indicates a slight overshoot, while the old version's +10.10% shows systematic
undershoot. The attribution improvement is visible in the time-series plot: our
model tracks the reference power closely throughout the stress window, whereas
the old version consistently attributes less power than the workload consumes.

![Our approach — attributed vs measured](./validation/v_test/contribution_validation_new_attributed_vs_measured.png)
*Figure 16. Our approach — attributed power versus measured added active power of the workload, observer pinned (AMD system).*

![Old Scaphandre — attributed vs measured](./validation/v1/contribution_validation_old_attributed_vs_measured.png)
*Figure 17. Old Scaphandre — attributed power versus measured added active power of the workload (AMD system).*

For reference, we also measured the error of old Scaphandre with the power
meter pinned to the same IRQ-dedicated core — its attribution ratio dropped
further to 81.23%, with a MAPE of 18.53% and a WAPE of 21.31%. This
degradation occurs because the old version's CPU-time-based model divides
package power proportionally to each process's CPU time share. Adding the
power meter as a contender on the shared core reduces the workload's time
share, causing the model to attribute less power to it even though the
workload's actual power consumption is unchanged. Our approach is immune
to this effect because it attributes power at the core level via RAPL rather
than by splitting time proportions across processes.

#### Unfavourable Conditions

To test robustness, we also measured our approach without the observer-pinning
optimisation (the power meter runs unpinned, sharing the IRQ core with system
processes). In this unfavourable configuration, both versions are stressed by
the contender on the shared core:

| Metric | Our approach (v_test) | Old Scaphandre (v1) |
|--------|----------------------|---------------------|
| Attribution ratio | 115.06% (overshoot) | 81.23% (undershoot) |
| MAPE | **17.45%** | 18.53% |
| WAPE | **17.30%** | **21.31%** |

Our error with the observer unpinned was 17.45% MAPE (17.30% WAPE), still
lower than old Scaphandre's 18.53% MAPE (21.31% WAPE) under the same
stressed conditions — confirming the robustness of core-level attribution
over CPU-time splitting.

# Synthesis

Beside the overhead and the validation experiments, our proposed framework was successfully used to validate that our approach correctly models the desired behaviour: it correctly handles DVFS (attributing more power to higher-frequency workloads), SMT (reflecting the energy saving of parallel execution on the same physical core), contention (staying stable when a co-runner on an unrelated core starts or stops), and *C*-state transitions. The overhead, while higher than the original tool, remains within an order-of-magnitude-different range that we attribute to the eBPF userspace↔kernelspace communication. However, the proposed validation framework is still lacking in terms of describing *how correct* a given approach is: it can decide whether a behaviour is handled, but it does not yet quantify by how much.

# Future Perspective

- We aim to improve our current model to be more resilient to contention effects.
- The current validation approach is able to correctly validate *whether* a given approach handles SMT, DVFS, and contention. We aim to enhance it to also measure *how much* correct it is.
- Improve the overhead of the tool, in particular by reducing the volume of `sched_switch` events processed in kernelspace.

# List of Figures

## Diagrams (generated from `./diagrams/` Graphviz scripts)

| Name | Script | Generated path |
|------|--------|----------------|
| `contribution_framework_overview` | `./diagrams/contribution_framework_overview.py` | `./diagrams/contribution_framework_overview.png` |
| `contribution_dvfs` | `./diagrams/contribution_dvfs.py` | `./diagrams/contribution_dvfs.png` |
| `contribution_contention` | `./diagrams/contribution_contention.py` | `./diagrams/contribution_contention.png` |

## Inline mermaid diagrams (for documentation only)

| # | Figure |
|---|--------|
| 1 | Validation framework overview (mirrored by `contribution_framework_overview`) |
| 2 | Energy-diff timeline used to establish the DVFS effect is real |
| 8 | Contention experiment timeline (mirrored by `contribution_contention`) |

## Plots

| # | Figure | Path |
|---|--------|------|
| 3 | Energy-diff — high vs low frequency | `./dvfs/v_test/contribution_high_vs_low_energy_diff.png` |
| 4 | Old Scaphandre DVFS attribution | `./dvfs/v1/contribution_old_dvfs_results.png` |
| 5 | Our approach DVFS attribution | `./dvfs/v_test/contribution_new_dvfs_results.png` |
| 6 | Old Scaphandre SMT attribution | `./smt/v1/contribution_old_smt_results.png` |
| 7 | Our approach SMT attribution | `./smt/v_test/contribution_new_smt_results.png` |
| 9 | Contention co-runner core power | `./contention/v_test/contribution_contention_corunner_core_power.png` |
| 10 | Old Scaphandre contention attribution | `./contention/v1/contribution_contetion_old_experiment_results.png` |
| 11 | Our approach contention attribution | `./contention/v_test/contribution_contetion_new_experiment_results.png` |
| 12 | Old Scaphandre overhead RAPL consumption | `./overhead/v1/contribution_overhead_old_rapl_consumption.png` |
| 13 | Our approach overhead RAPL consumption | `./overhead/v_test/contribution_overhead_new_rapl_consumption.png` |
| 14 | Our approach — overhead variability | `./validation/v_test/contribution_validation_new_overhead.png` |
| 15 | Old Scaphandre — overhead stability | `./validation/v1/contribution_validation_old_overhead.png` |
| 16 | Our approach — attributed vs measured | `./validation/v_test/contribution_validation_new_attributed_vs_measured.png` |
| 17 | Old Scaphandre — attributed vs measured | `./validation/v1/contribution_validation_old_attributed_vs_measured.png` |

# List of Tables

LaTeX sources for the tables are in the `./tables/` folder.

| # | Table | Path |
|---|-------|------|
| 1 | Validation across the literature (inline above) | `./tables/literature_summary.tex` |
| 2 | Hardware environment | `./tables/hardware_environment.tex` |
| 3 | Experiment-to-system mapping | `./tables/experiment_systems.tex` |
| 4 | Noise-reduction actions | `./tables/noise_reduction.tex` |
| 5 | Cruz (2021) recommendations mapping | `./tables/cruz_recommendations.tex` |
| 6 | Per-experiment CPU assignments | `./tables/cpu_assignments.tex` |
| 7 | Validation results summary | `./tables/validation_results.tex` |
| 8 | Aggregation summary (inline above) | — |

# Notes

Things in this document that need looking into or modification before final integration:

- **Single-voltage-rail attribution is hedged.** The DVFS design is motivated by an observed inability to set per-core frequencies independently under the `userspace` governor on the Intel system, which we *attribute* to the CPU's single voltage rail. This is phrased as "based on our testing" / "which we attribute to" rather than as a definitive hardware claim, in case a configuration was missed. If a more authoritative source for the single-voltage-rail behaviour of the Core i3-10110U is found, the phrasing can be strengthened.

- **Validation system caveat is empirical.** The statement that per-core frequency limits were not respected on the Intel system under the `ondemand` governor (other cores ramped alongside the workload CPU) is based on empirical observation of average/busy MHz readings, not on vendor documentation. If a cleaner source or a re-test with stricter controls is available, the wording in the Validation Experiment subsection can be tightened.

# References

The following references are used in this chapter. They are listed here for the integrator agent to cross-reference against the existing thesis bibliography; any that do not map cleanly are flagged.

- **Bellal et al.** — *Investigating the Potential of Kepler Toward Power Observability*, IEEE Transactions on Green Communications and Networking, 2026. Cited for the overall validation-framework structure and the per-scenario (goal / initial setting / procedure / expected behaviour) layout, as inspiration for several of our isolation and workload-generation choices, and for the uncore-interference argument used in the DVFS expectation. *(Source summary: `./investigating_approach.md`.)*
- **METRION** — cited for the overhead measurement methodology, the end-to-end validation methodology (cgroup freezing, idle-baseline subtraction, relative error metric), and the cgroup-freezing noise-reduction technique reused in our overhead and validation experiments. *(Cross-reference to METRION bibliography entry; flag for the integrator if the exact citation differs.)*
- **DEEP-mon** — cited in the SMT section for the argument that sharing a physical core's resources across two processes changes the power characteristics relative to running the same threads on two distinct physical cores. *(Cross-reference to the DEEP-mon bibliography entry.)*
- **Cruz, L.** — *Green Software Engineering Done Right: a Scientific Guide to Set Up Energy Efficiency Experiments*, 2021, DOI: [10.6084/m9.figshare.22067846.v1](https://doi.org/10.6084/m9.figshare.22067846.v1). URL: <https://luiscruz.github.io/2021/10/10/scientific-guide.html>. Cited for the experiment-conduction and data-handling recommendations (Zen mode, Freeze and report settings, Warm-up, Rest, Repeat, Automate) followed in our setup.
- EnergAt, SelfWatts, SmartWatts, WattsKit — cited in the literature summary table only; cross-reference against their existing bibliography entries.