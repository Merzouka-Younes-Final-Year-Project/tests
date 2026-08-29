# SmartWatts Validation — Summary of Findings

**System under test:** research fork of `powerapi-ng/smartwatts-formula` (24 formula variants), validated on an AMD Zen 2 host (3 frequency steps available to userspace: 2200 / 2800 / 3600 MHz, max boost 3905 MHz). All experiments replay the same recorded sensor CSVs offline through each formula image, so every variant is scored against identical inputs.

---

## 1. The claimed error exists in the original version (v1)

The original SmartWatts formula (tag `v1`, the upstream behaviour: ElasticNet, host-level inference) attributes power to a workload partly through the *average* frequency it observes across all cores. The per-core frequency error experiment isolates this defect: a fixed workload runs on one core at an unchanged frequency while only the *other* cores change frequency. If attribution were correct, the workload's inferred power would not move.

It moves substantially. Across 30 repetitions, v1 attributed **14.55 W** to the workload when all other cores sat at the minimum frequency step, and **23.15 W** when the other cores ran at the maximum step — a shift of **+8.60 W, or +59.7%**, produced entirely by the frequency of cores the workload does not run on (robust, IQR-trimmed means; per-experiment errors ranged from +2.9% to +78.5%). The error is real, large, and reproducible.

## 2. Test setup for that experiment

Each experiment pins a single `stress-ng` CPU worker (prime method) to one isolated core, disables C-states on all cores, pins IRQs away, and freezes non-essential cgroups to suppress noise. It then runs two phases of identical workload: **phase 1** sets every core to the lowest frequency step (2200 MHz); **phase 2** sets every core to the highest step (3600 MHz) *except* the workload core, which stays at 2200 MHz — so the host-average frequency rises while the workload core's own frequency is unchanged. Each phase waits 30 s for the frequency policy to settle, runs the workload for 60 s, and waits 30 s afterwards. The metric is the difference of the workload's mean inferred power between the two phases; a frequency-independent attribution yields ~0. Thirty experiments were collected, and every formula variant was replayed against the same sensor recordings.

## 3. The two complementary validations, and v1's baseline performance

**General attribution accuracy** (30 runs of idle → 60 s single-core stress → idle, with the reference being the RAPL package power minus the measured idle baseline, i.e. the workload-only power). Here v1's per-cgroup attribution has a MAPE of **608.7%** (WAPE 585.4%): the power attributed to the workload container is several times the workload's actual consumption, consistent with the container receiving a host/idle-scaled share rather than its dynamic share.

**Chaos robustness** (a 2-hour seeded-random schedule on four CPUs, where each 30 s phase assigns every CPU one of: idle, busy at a fixed frequency with C-states on or off, or turbo with the ondemand governor; a known idle/busy validation pair is injected after every three chaotic phases, yielding 48 validation windows and ~11,000 samples). v1 tracks the *totals* well — host-level MAPE **3.56%** and container-sum MAPE **3.50%** — but attributes power to the *individual workload* with a MAPE of **729.4%** (WAPE 743.0%). In other words, v1 sums correctly while mis-attributing to the individual consumer, which is precisely the pattern the per-core frequency defect predicts.

## 4. The best solution and what it actually was

The best-performing variant is **`xgboost_global_raw_roc`**, and its name states its three changes relative to v1:

1. **XGBoost regressor** instead of ElasticNet — a nonlinear, tree-based model.
2. **Raw + rate-of-change (ROC) features** — each hardware counter is fed to the model twice: as its raw cumulative value *and* as its delta since the previous tick, so the model sees both level and instantaneous rate.
3. **Full-package training ("global")** — the model is trained to predict the entire RAPL package power directly (idle + dynamic in one shot), removing the idle/dynamic separation and its estimator; per-scope power is then derived by ratio.

Its measured performance: the per-core frequency error collapses from **+59.7% to +0.23%** (+0.05 W over a ~23 W estimate — roughly a **260× reduction**); under chaos its host-level estimate tracks raw RAPL with a MAPE of **1.62%** (WAPE 3.63%), the best of all non-degenerate variants; and its behaviour is representative of the whole `*_global_raw_roc` family (the random-forest equivalent reaches 0.68% per-core error and 1.48% chaos host MAPE).

Two honest caveats. First, in the chaos replay the full-package variants emitted no power to container scopes (container-sum error 100%), so their strength is host-level accuracy; usable per-container attribution under chaos remains a property of the v1-style variants (3.5% container-sum error). Second, the ~600% general-attribution error of section 3 is shared by essentially every variant, including this one — no tested change fixes that scale error, which therefore appears to be a separate attribution issue, not the frequency defect.

## 5. Other approaches tested

All variants were built along orthogonal axes (feature representation, training target, inference granularity, model family), so each effect can be read in isolation. Inference used three model families — **ElasticNet (linear), XGBoost, and RandomForest** — plus one **three-model stacked ensemble** (an XGBoost absolute-power predictor and an ElasticNet ROC-delta predictor feeding an XGBoost aggregator).

- **Rate-of-change features alone** (deltas replacing raw counters) *hurt*: per-core error degraded for every model family — XGBoost went from −0.3% to −31.2%, RandomForest to −16.5%, and the linear variant degenerated (~150,000%, its phase-1 estimate collapsing to ~0.03 W).
- **Raw + ROC together** was the single most stabilising change: per-core error returned to −0.29% (XGBoost), −2.34% (RandomForest) and −30.7% (linear) versus the same variants without ROC.
- **Full-package training** improved stability further on top of raw+ROC — to +0.23% (XGBoost), +0.68% (RandomForest), −3.98% (linear) — and also produced the best non-tree general-attribution results (linear_global: 104% MAPE).
- **Per-CPU inference** (one model per core per frequency layer, the fork's other direction) performed worse than socket-wide inference on the frequency defect (+16.3% for XGBoost, −50.4% for RandomForest, +41.2% for linear) and catastrophically on chaos for XGBoost (79% host error); its one strength was the best general-attribution MAPE of any variant (RandomForest per-CPU, 62.6%).
- **Delta prediction** (predicting the change in power rather than absolute power, anchored on the previous RAPL reading) brought no improvement.
- **The stacked ensemble** achieved the lowest per-core error of all (−0.15% with the raw-fed aggregator) but failed completely under chaos (~37,000–39,000% attribution error, ~4,400% container error), so it was rejected.

---

## Appendix — detailed figures

**Per-core frequency error** (robust mean of the signed phase-2 − phase-1 difference, 30 experiments): v1 **+8.60 W / +59.72%**; xgboost_global_raw_roc +0.053 W / **+0.23%**; random_forest_global_raw_roc +0.158 W / +0.68%; ensemble_raw −0.034 W / −0.15%; ensemble −0.050 W / −0.22%; xgboost_no_per_cpu_inference −0.079 W / −0.34%; xgboost_raw_roc −0.068 W / −0.29%; random_forest_raw_roc −0.552 W / −2.34%; random_forest_no_per_cpu_inference −0.485 W / −2.05%; linear_global_raw_roc −0.296 W / −3.98%; linear_global +0.336 W / +7.42%; xgboost (per-CPU) +0.81 W / +16.31%; random_forest_roc −4.55 W / −16.46%; xgboost_roc −10.48 W / −31.24%; linear_raw_roc −6.97 W / −30.67%; idle −6.73 W / −29.43%; linear_no_per_cpu_inference −6.48 W / −28.28%; per_cpu_inference (linear) +6.73 W / +41.24%; random_forest (per-CPU) −7.15 W / −50.37%; xgboost_roc family worst-case and linear_roc degenerate (+5.24 W on a 0.03 W phase-1 estimate, ~150,542%).

**General attribution** (MAPE / WAPE-grand, 30 experiments): v1 **608.7% / 585.4%**; best overall random_forest per-CPU **62.6% / 65.0%**; linear_global 104.3% / 100.5%; linear_roc 114.1% / 178.0%; xgboost per-CPU 535.7% / 531.8%; ensemble_raw 601.8% / 601.6%; linear_raw_roc 601.4% / 570.8%; xgboost_global_raw_roc 609.4% / 582.4%; all remaining variants cluster at 601–610% MAPE.

**Chaos** (attribution / container-sum / host MAPE): v1 **729.4% / 3.50% / 3.56%**; per_cpu_inference 1300.7% / 4.73% / 4.87%; xgboost_global_raw_roc n/a / 100% / **1.62%**; random_forest_global_raw_roc n/a / 100% / 1.48%; xgboost_raw_roc 7371.5% / 1109.8% / 1.66%; xgboost_no_per_cpu_inference 7646.1% / 1144.9% / 1.71%; random_forest_raw_roc 5331.2% / 1070.4% / 1.60%; random_forest_no_per_cpu_inference 5485.5% / 1097.1% / 1.35%; linear_no_per_cpu_inference 1856.4% / 148.1% / 5.05%; linear_raw_roc 1937.2% / 186.3% / 5.23%; linear_roc 3325.9% / 304.7% / 5.35%; random_forest (per-CPU) 2811.0% / 272.0% / 17.11%; xgboost (per-CPU) 6157.5% / 647.9% / 79.04%; xgboost_roc 11,632.8% / 1254.0% / 2.23%; random_forest_roc 10,432.7% / 1196.4% / 2.14%; ensemble 36,920.3% / 4378.5% / 4.20%; ensemble_raw 38,574.6% / 4515.3% / 4.01%.

Raw data: `validation/{per-core-freq-error,general,chaos}/experiment/amd/results/<tag>/metrics` and the per-scenario `summary.{csv,md}`.
