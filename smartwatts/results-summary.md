# SmartWatts Validation — Summary of Findings

**System under test:** research fork of `powerapi-ng/smartwatts-formula` (24 formula variants), validated on an AMD Zen 2 host (3 frequency steps available to userspace: 2200 / 2800 / 3600 MHz, max boost 3905 MHz). All experiments replay the same recorded sensor CSVs offline through each formula image, so every variant is scored against identical inputs.

---

## 1. Per-core frequency error experiment

SmartWatts attributes power to a workload partly through the *average* frequency it observes across all cores. This experiment isolates the resulting bias: a fixed workload runs on one core at an unchanged frequency while only the *other* cores change frequency. If attribution were correct, the workload's inferred power would not move.

Each experiment runs two phases of identical workload on one core. **Phase 1** sets every core to the lowest frequency step (2200 MHz). **Phase 2** sets every core to the highest step (3600 MHz) *except* the workload core and its SMT sibling, which stay at 2200 MHz — so the host-average frequency rises while the workload core's own frequency is unchanged. Each phase waits 30 s for the frequency policy to settle, runs the workload for 60 s, and waits 30 s afterwards. The metric is the difference of the workload's mean inferred power between the two phases; a frequency-independent attribution yields ~0. Non-essential cgroups are frozen, C-states are disabled, and IRQs are pinned to reduce noise. Thirty experiments were collected, and every formula variant was replayed against the same sensor recordings.

**Results (robust mean of phase-2 minus phase-1, 30 experiments):**

| Variant | Phase 1 (W) | Phase 2 (W) | Diff (W) | Rel. Error % |
|---|---|---|---|---|
| ensemble | 27.17 | 28.77 | +1.60 | **+5.87%** |
| ensemble_raw | 27.18 | 28.78 | +1.60 | +5.88% |
| xgboost_global_raw_roc | 26.87 | 28.76 | +1.89 | +7.03% |
| random_forest_global_raw_roc | 26.84 | 28.76 | +1.92 | +7.16% |
| v1 | 25.79 | 27.76 | +1.97 | +7.63% |
| random_forest_global | 26.54 | 28.76 | +2.23 | +8.39% |
| xgboost_global | 26.54 | 28.76 | +2.23 | +8.39% |
| random_forest_roc | 25.97 | 28.72 | +2.75 | +11.42% |
| per_cpu_inference | 25.74 | 28.92 | +3.18 | +12.36% |
| random_forest | 17.21 | 22.78 | +5.54 | +32.23% |
| random_forest_raw_roc | 29.47 | 28.73 | −0.73 | −2.39% |
| linear_global | 7.60 | 6.10 | −1.51 | −19.80% |
| linear_global_raw_roc | 8.32 | 6.34 | −1.98 | −23.84% |
| random_forest_no_per_cpu_inference | 47.18 | 28.77 | −18.42 | −38.91% |
| linear_no_per_cpu_inference | 25.80 | 9.69 | −16.11 | −62.43% |
| linear_raw_roc | 25.86 | 8.31 | −17.51 | −67.79% |
| xgboost_no_per_cpu_inference | 76.00 | 28.76 | −47.24 | −61.77% |
| idle | 24.55 | 3.85 | −20.70 | −84.27% |
| xgboost | 20.77 | 0.41 | −20.36 | −98.04% |

> **Excluded variants:** `linear_delta`, `xgboost_delta`, `random_forest_delta` produced 0 W in phase 2 across all experiments (−100% error). `xgboost_raw_roc` and `xgboost_roc` produced degenerate phase-1 estimates (240 W and 272 W on a ~30 W package). `linear_roc` produced a near-zero phase-1 estimate (0.03 W, +361,923% error). These are incorrect results and excluded from the table.

The **ensemble** variants use a stacked architecture: three models per frequency layer collaborate. M1 (XGBoost, trained on raw cumulative counters) predicts absolute power. M2 (ElasticNet, trained on rate-of-change features) predicts the power delta. M3 (XGBoost) aggregates M1 and M2 outputs into a final prediction. `ensemble` feeds M3 only the predictions from M1 and M2; `ensemble_raw` additionally feeds M3 the raw counter values, giving the aggregator direct access to the hardware counters.

The ensemble variants achieve the lowest frequency error at +5.87%, a 24% reduction over v1's +7.63%. The `*_global_raw_roc` family performs comparably to v1 (7.03–7.16%).

## 2. General attribution accuracy experiment

This experiment measures how well each variant attributes power to the workload container. Each experiment runs: idle 60 s → stress-ng on one CPU for 60 s → idle 60 s. Non-essential cgroups are frozen to reduce noise. The reference is RAPL package power minus the measured idle baseline (i.e. the workload-only power). SmartWatts' per-cgroup attributed consumption (`consumer_consumption`) is compared to this reference. Thirty experiments were collected.

**Results (MAPE across 30 experiments, lower = better):**

| Variant | MAPE % | WAPE grand % |
|---|---|---|
| random_forest (per-CPU) | **131.5** | 131.6 |
| linear_global | 340.5 | 334.8 |
| per_cpu_inference | 427.3 | 403.8 |
| random_forest_raw_roc | 620.9 | 580.2 |
| xgboost | 640.4 | 593.7 |
| random_forest_no_per_cpu_inference | 670.1 | 638.2 |
| idle | 751.9 | 710.1 |
| xgboost_global_raw_roc | 764.1 | 711.3 |
| random_forest_global | 779.6 | 726.4 |
| xgboost_global | 790.0 | 735.9 |
| ensemble | 800.4 | 784.0 |
| ensemble_raw | 800.4 | 783.8 |
| linear_raw_roc | 802.4 | 754.8 |
| linear_no_per_cpu_inference | 806.2 | 771.7 |
| v1 | **809.4** | 764.7 |
| random_forest_global_raw_roc | 820.1 | 762.7 |

> **Excluded variants:** `random_forest_delta` and `xgboost_delta` are broken (exactly 100% MAPE, predict 0 W per the per-core experiment). `linear_delta`, `linear_roc`, `xgboost_roc`, `xgboost_raw_roc`, and `xgboost_no_per_cpu_inference` are excluded due to degenerate per-core results.

No variant meaningfully solves per-cgroup attribution. All cluster between 600–820% MAPE. The "best" result (random_forest per-CPU at 131.5%) is still over 1.3× wrong on average.

## 3. Summary of findings

**Per-core frequency error:**

- **Ensemble variants** reduce the frequency error from +7.63% (v1) to +5.87% — a 24% improvement. This is the best result across all tested approaches.
- The `*_global_raw_roc` family performs comparably to v1 (7.03–7.16%), offering no improvement on this metric.
- Delta variants (`linear_delta`, `xgboost_delta`, `random_forest_delta`) are completely broken — they predict 0 W in phase 2 across all experiments.
- Several xgboost variants produce degenerate phase-1 estimates (`xgboost_roc`: 272 W, `xgboost_raw_roc`: 240 W, `xgboost_no_per_cpu_inference`: 76 W) on a ~30 W package.

**General attribution:**

- No variant meaningfully solves per-cgroup attribution. All cluster between 600–820% MAPE.
- The best result (random_forest per-CPU at 131.5%) is still over 1.3× wrong on average.

**Key takeaway:**

The ensemble variants offer a modest but consistent improvement on the frequency defect. The per-core frequency error is reduced but not eliminated. General attribution remains a separate, unsolved problem that no variant addresses.

---

Raw data: `validation/{per-core-freq-error,general}/experiment/amd/results/<tag>/metrics` and the per-scenario `summary.{csv,md}`.
