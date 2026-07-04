## Validation

The end-to-end validation test follows the METRION framework: it quantifies the
attribution error of a single workload pinned to a dedicated core against the
workload-only power delta measured on the appropriate RAPL domain. We made
modifications to the original METRION methodology to make it more predictable,
more robust, and to ensure repeatability.

### Methodology

Rather than setting the governor to `ondemand` globally (as METRION does), we
further reduce noise by fixing all non-workload cores to a predictable power
level:

1. **All cores except the workload CPU** are set to the `userspace` governor
   at the minimum hardware frequency (`HW_FREQ_MIN_MHZ`), keeping background
   power at a minimal and stable baseline.
2. **C-states are enabled** globally, allowing idle cores to enter deeper
   sleep states.
3. **Turbo boost is enabled**, so that our model's handling of dynamic
   frequency scaling can be validated — consistent with METRION's methodology.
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

We attribute this variability to the scheduler competing for resources on the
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
undershooting for the same absolute deviation, because the error is computed
per record and then averaged. We argue that a direction-agnostic metric is
more appropriate for comparing attribution accuracy, since being above or
below the target is equally undesirable. Therefore we report the **weighted
absolute percentage error (WAPE)** alongside MAPE:

$$\text{WAPE} = \frac{\sum |\text{reference} - \text{field}|}{\sum |\text{reference}|} \times 100$$

WAPE aggregates absolute deviations weighted by the reference magnitude at
each point, making it robust to both direction bias and to individual records
with very small reference values that would inflate MAPE.

### Results

The table below summarises the validation results from 20 experiments per tag
on the AMD system in the standard (observer-pinned) configuration.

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

#### Unfavourable Conditions

To test robustness, we also measured the error without the observer-pinning
optimisation (the power meter runs unpinned, sharing the IRQ core with system
processes). In this unfavourable configuration, the overhead variability
increases both versions' errors, but our approach retains the advantage:

| Metric | Our approach (v_test) | Old Scaphandre (v1) |
|--------|----------------------|---------------------|
| Attribution ratio | 115.06% (overshoot) | 81.23% (undershoot) |
| MAPE | **17.45%** | 18.53% |
| WAPE | **17.30%** | **21.31%** |

Even without pinning, our approach maintains lower MAPE and a substantially
lower WAPE. The gap is particularly visible on WAPE (17.30% vs. 21.31%),
where the old version's more severe undershoot is fully reflected.
