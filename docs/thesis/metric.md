# Metrics

This section defines the metrics used to quantify the tool's performance across the four experiment categories. In all cases, per-experiment values are combined into a final result by arithmetic mean across experiments.

## Overhead

The overhead experiment compares total package power (via RAPL) before and after starting Scaphandre. The recorder polls `/sys/class/powercap/intel-rapl:0/energy_uj` at 2-second intervals; power values are converted to watts as Δenergy / Δtime. Samples are split at the `enable` timestamp, with the `start` column marking the beginning of the before-window and the `end` column marking the end of the after-window. Per-experiment arithmetic means are computed separately for the before and after windows.

**Power difference.** The raw change in package power:

```
ΔP = P̅_after − P̅_before           [watts]
```

where P̅ is the arithmetic mean of the power samples in the respective window. A positive value indicates that Scaphandre increases the measured consumption.

**Fractional overhead.** The power difference normalised by the baseline:

```
δP = ΔP / P̅_before                [fraction, often × 100 → %]
```

Reported in the thesis as a percentage (× 100). For example, δP = 0.0211 corresponds to an overhead of 2.11%.

**Aggregate.** Both metrics are averaged arithmetically across experiments.

## Contention

The contention experiment compares the workload's attributed power before and after two key transitions: the target stressor starting (start_error) and the target stressor stopping (stop_error). Samples are split by the respective transition timestamp, with the before-window running up to that transition and the after-window extending to the next transition boundary. The field of interest is `workload_consumption` (in µW). Per-experiment arithmetic means are computed for each window.

**Power difference.** The change in the workload's attributed power across a transition:

```
ΔC = C̅_after − C̅_before          [µW]
```

C̅ is the arithmetic mean of the workload's attributed power in each window.

**Absolute relative change.** The absolute power difference normalised by the baseline, expressed as a percentage:

```
|ΔC| / C̅_before × 100            [%]
```

Always non-negative. A value near 0 % indicates that the workload's attribution is stable across the transition (contention-resilient).

**Aggregate.** The per-experiment diff values are averaged arithmetically across experiments. The per-experiment relative changes are averaged the same way.

## Validation

The validation experiment compares the tool's attributed power (`consumer_consumption`) against the workload-only power delta computed from RAPL (`consumption`). The delta is obtained as the difference between the active-window and idle-window arithmetic means of the socket/core RAPL reading. All metrics are computed per-record (each RAPL sample has a matching `consumer_consumption` from the tool).

To reduce the influence of transient outliers, per-experiment results use a **robust mean** instead of a plain arithmetic mean. Outliers are removed using Tukey's fences: given a sorted list of values, let Q₁ = value at index ⌊n × 0.25⌋, Q₃ = value at index ⌊n × 0.75⌋, and IQR = Q₃ − Q₁. Values outside [Q₁ − k × IQR, Q₃ + k × IQR] are discarded, and the robust mean is the arithmetic mean of the remaining values. The default fence multiplier is k = 1.5.

**Attribution ratio.** The fraction of the measured power that the tool attributes to the workload:

```
R = consumer_consumption / consumption × 100    [%]
```

A ratio of 100 % means perfect attribution. Values above 100 % indicate over-attribution (the tool assigns more power than the measurement shows), values below indicate under-attribution. Per-experiment: robust mean of the per-record ratios. Aggregate: arithmetic mean across experiments.

**Signed error.** The per-record error, signed:

```
E = (consumption − consumer_consumption) / consumption × 100   [%]
```

Per-experiment: robust mean of the per-record signed errors. A positive mean indicates systematic underestimation of the workload's consumption, a negative mean indicates systematic overestimation. Aggregate: arithmetic mean across experiments.

**Mean absolute percentage error.** The absolute value of the signed error, averaged:

```
MAPE = robust_mean(|E|)                             [%]
```

Per-experiment: robust mean of the absolute per-record errors. Always non-negative; lower is better. Aggregate: arithmetic mean across experiments.

**Weighted absolute percentage error.** The sum of absolute errors weighted by the sum of reference values:

```
WAPE = Σ|consumption − consumer_consumption| / Σ|consumption| × 100   [%]
```

Unlike MAPE, which weights each record equally, WAPE gives more weight to records with a larger reference value, making it less sensitive to small-reference outliers. The per-experiment WAPE is computed directly from the equation above. The aggregate WAPE (grand total) is recomputed from the sum of all per-experiment numerators over the sum of all per-experiment denominators, not from an average of per-experiment WAPEs. A per-experiment average of WAPEs is also reported for comparison.

## Aggregation Summary

| Level | Overhead / Contention | Validation |
|-------|-----------------------|------------|
| Per-record → per-experiment | Arithmetic mean | Robust mean (Tukey fences, k = 1.5); WAPE is a weighted sum ratio |
| Per-experiment → aggregate | Arithmetic mean | Arithmetic mean; WAPE grand total uses pooled sums |
