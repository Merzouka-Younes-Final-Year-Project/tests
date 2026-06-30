import statistics as _stats


def robust_mean(values, iqr_factor=1.5):
    if not values:
        return 0.0
    sorted_vals = sorted(values)
    n = len(sorted_vals)
    q1 = sorted_vals[int(n * 0.25)]
    q3 = sorted_vals[int(n * 0.75)]
    iqr = q3 - q1
    lo = q1 - iqr_factor * iqr
    hi = q3 + iqr_factor * iqr
    filtered = [v for v in sorted_vals if lo <= v <= hi]
    return _stats.mean(filtered) if filtered else _stats.mean(values)
