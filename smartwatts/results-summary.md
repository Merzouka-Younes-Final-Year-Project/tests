# SmartWatts Validation — Summary of Findings

**System under test:** research fork of `powerapi-ng/smartwatts-formula` (24 formula variants), validated on an AMD Zen 2 host (3 frequency steps available to userspace: 2200 / 2800 / 3600 MHz, max boost 3905 MHz). All experiments replay the same recorded sensor CSVs offline through each formula image, so every variant is scored against identical inputs.

---

## 1. Per-core frequency error experiment

SmartWatts attributes power to a workload partly through the *average* frequency it observes across all cores. The original SmartWatts formula (tag `v1`) therefore has a dependency on the frequency of cores the workload does not run on. This experiment tests whether that dependency produces a measurable attribution error: a fixed workload runs on one core at an unchanged frequency while only the *other* cores change frequency. If attribution were correct, the workload's inferred power would not move.

Each experiment runs two phases of identical workload on one core. **Phase 1** sets every core to the lowest frequency step (2200 MHz). **Phase 2** sets every core to the highest step (3600 MHz) *except* the workload core and its SMT sibling, which stay at 2200 MHz — so the host-average frequency rises while the workload core's own frequency is unchanged. Each phase waits 30 s for the frequency policy to settle, runs the workload for 60 s, and waits 30 s afterwards. The metric is the difference of the workload's mean inferred power between the two phases; a frequency-independent attribution yields ~0. Non-essential cgroups are frozen, C-states are disabled, and IRQs are pinned to reduce noise. Thirty experiments were collected, and every formula variant was replayed against the same sensor recordings.

**Results (robust mean of phase-2 minus phase-1, 30 experiments):**

| Variant | Phase 1 (W) | Phase 2 (W) | Diff (W) | Rel. Error % |
|---|---|---|---|---|
| **ensemble_raw** | **27.17** | **28.75** | **+1.58** | **+5.82%** |
| ensemble | 27.17 | 28.77 | +1.60 | +5.89% |
| xgboost_global_raw_roc | 26.86 | 28.76 | +1.90 | +7.07% |
| random_forest_global_raw_roc | 26.83 | 28.76 | +1.93 | +7.20% |
| **v1 (original)** | **25.79** | **27.76** | **+1.97** | **+7.63%** |
| xgboost_global | 26.54 | 28.76 | +2.22 | +8.37% |
| random_forest_global | 26.54 | 28.76 | +2.22 | +8.38% |
| per_cpu_inference | 25.74 | 28.92 | +3.18 | +12.36% |
| random_forest_raw_roc | 25.02 | 28.73 | +3.71 | +14.63% |
| random_forest_roc | 23.85 | 28.73 | +4.88 | +20.05% |
| random_forest | 17.21 | 22.78 | +5.54 | +32.23% |
| linear_global | 7.73 | 6.10 | −1.63 | −21.12% |
| linear_global_raw_roc | 8.43 | 6.34 | −2.10 | −24.86% |
| random_forest_no_per_cpu_inference | 47.18 | 28.77 | −18.42 | −38.91% |
| xgboost_no_per_cpu_inference | 76.00 | 28.76 | −47.24 | −61.77% |
| linear_no_per_cpu_inference | 25.80 | 9.69 | −16.11 | −62.43% |
| linear_raw_roc | 25.87 | 8.31 | −17.56 | −67.87% |
| idle | 24.55 | 3.85 | −20.70 | −84.27% |
| xgboost | 20.77 | 0.41 | −20.36 | −98.04% |

> **Excluded variants:** `linear_delta` (0.34 → 0.02 W, −91.58%), `xgboost_delta` (0.00 → 0.00 W, −100%), and `random_forest_delta` (0.04 → 0.00 W, −100%) all produce essentially 0 W for the workload in phase 2. `xgboost_raw_roc` and `xgboost_roc` produce degenerate phase-1 estimates (211 W and 152 W on a ~30 W package). `linear_roc` produces a near-zero phase-1 estimate (0.04 W, +1,398,781% error). These are incorrect results and excluded from the table.

The **ensemble** variants use a stacked architecture: three models per frequency layer collaborate. M1 (XGBoost, trained on the sensor's counter values as received — called *raw* features) predicts absolute power. M2 (ElasticNet, trained on *rate-of-change* features — the tick-to-tick difference of each counter, `x[t] − x[t−1]`, signed so that decreases are preserved) predicts the *power delta* (the change in power from one tick to the next, `rapl_t − rapl_{t−1}`). M3 (XGBoost) aggregates M1 and M2 outputs into a final prediction. `ensemble` feeds M3 only the predictions from M1 and M2; `ensemble_raw` additionally feeds M3 the raw counter values, giving the aggregator direct access to the hardware counters.

v1 shows a +7.63% shift in inferred power between the two phases — a change produced entirely by the frequency of cores the workload does not run on. This confirms that the original SmartWatts formula is sensitive to average-frequency changes, as hypothesised. The `ensemble_raw` variant achieves the lowest frequency error at +5.82%, a 24% reduction over v1's +7.63%; `ensemble` follows closely at +5.89%. The `*_global_raw_roc` family — variants trained on the full RAPL package power directly (*global*, idle + dynamic combined rather than predicted separately), using both the raw counter values and their tick-to-tick differences (*raw_roc*) — performs comparably to v1 (7.07–7.20%).

## 2. General attribution accuracy experiment

This experiment measures how well each variant attributes power to the workload container. Each experiment runs: idle 60 s → stress-ng on one CPU for 60 s → idle 60 s. Non-essential cgroups are frozen to reduce noise. The reference is RAPL package power minus the measured idle baseline (i.e. the workload-only power). SmartWatts' per-cgroup attributed consumption (`consumer_consumption`) is compared to this reference. Thirty experiments were collected.

**Results (MAPE across 30 experiments, lower = better):**

| Variant | MAPE % | WAPE grand % |
|---|---|---|
| random_forest (per-CPU) | **131.5** | 131.6 |
| random_forest_roc | 253.0 | 241.3 |
| linear_global | 343.6 | 321.5 |
| linear_global_raw_roc | 346.7 | 430.4 |
| per_cpu_inference | 427.3 | 403.8 |
| xgboost_no_per_cpu_inference | 547.2 | 522.7 |
| random_forest_raw_roc | 565.4 | 528.1 |
| xgboost | 640.4 | 593.7 |
| random_forest_no_per_cpu_inference | 670.1 | 638.2 |
| idle | 751.9 | 710.1 |
| random_forest_global | 760.8 | 709.0 |
| xgboost_global_raw_roc | 765.9 | 712.5 |
| ensemble_raw | 784.5 | 769.0 |
| xgboost_global | 787.7 | 733.9 |
| linear_raw_roc | 805.7 | 757.2 |
| linear_no_per_cpu_inference | 806.2 | 771.7 |
| v1 | **809.4** | 764.7 |
| random_forest_global_raw_roc | 810.1 | 753.8 |
| ensemble | 819.6 | 803.6 |

> **Excluded variants:** `random_forest_delta` is broken (exactly 100% MAPE, predicts 0 W per the per-core experiment). `xgboost_delta` shows a deceptively low 91.4% MAPE but is also broken — it predicts ≈0 W (per-core −100%), so the score reflects near-zero predictions rather than correct attribution. `linear_delta` (208.1%) likewise predicts ≈0 W in the per-core experiment. `linear_roc`, `xgboost_roc`, and `xgboost_raw_roc` are excluded due to degenerate per-core results.

No variant meaningfully solves per-cgroup attribution. Excluding the single random_forest outlier, variants cluster between 250–820% MAPE. The "best" result (random_forest per-CPU at 131.5%) is still over 1.3× wrong on average.

## 3. Summary of findings

**Per-core frequency error:**

- **v1 confirmed to have the frequency issue:** the original formula shifts its workload power estimate by +7.63% when only non-workload cores change frequency.
- **`ensemble_raw`** reduces this error to +5.82% — a 24% improvement, the best across all tested approaches; `ensemble` follows at +5.89%.
- The `*_global_raw_roc` family performs comparably to v1 (7.07–7.20%), offering no improvement on this metric.
- Delta-prediction variants (which model the power change `rapl_t − rapl_{t−1}` instead of absolute power) are completely broken — they predict ≈0 W in phase 2 across all experiments.
- Several xgboost variants produce degenerate phase-1 estimates (`xgboost_roc`: 152 W, `xgboost_raw_roc`: 211 W, `xgboost_no_per_cpu_inference`: 76 W) on a ~30 W package.

**General attribution:**

- No variant meaningfully solves per-cgroup attribution; variants cluster between 250–820% MAPE.
- The best result (random_forest per-CPU at 131.5%) is still over 1.3× wrong on average.

**Key takeaway:**

The experiment confirms that the original SmartWatts formula (v1) has the average-frequency attribution defect: its workload power estimate shifts +7.63% when only non-workload cores change frequency. The `ensemble_raw` variant offers a modest but consistent improvement, reducing this error to +5.82%, but the defect is not eliminated. General attribution remains a separate, unsolved problem that no variant addresses.

---

Raw data: `validation/{per-core-freq-error,general}/experiment/amd/results/<tag>/metrics` and the per-scenario `summary.{csv,md}`.
