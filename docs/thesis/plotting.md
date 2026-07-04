## Plotting Conventions

Throughout this chapter we use two types of time-series plots to present
experimental data. The choice between them depends on whether the focus is on
the general trend or on the variability between individual runs.

### Aggregated Plots

In an aggregated plot, data from all experiments is combined by bucketing
measurements at the same elapsed time and computing a summary statistic —
typically the mean — together with percentile bands (25th–75th and 5th–95th
percentiles, shown as shaded regions around the mean line). The result is a
single line with translucent bands that convey both the central tendency and
the spread of the data. We use aggregated plots when the general behaviour is
of interest and visual clutter from many overlapping lines would obscure the
pattern.

### Individual (Unaggregated) Plots

In an individual plot, each experiment is drawn as its own line on the same
axes, without combining them. This makes run-to-run variability directly
visible and allows outlier experiments to be identified — experiments that
deviate from the typical behaviour would be hidden in the percentile bands of
an aggregated plot. We use individual plots when the stability or
reproducibility of the results is part of the analysis.

The two formats are easy to distinguish at a glance: an aggregated plot shows
a single bold line with shaded bands around it, while an individual plot shows
many overlapping lines.

### Aggregation Method

The default summary statistic for aggregated plots is the **mean**. In
experiments where outlier experiments pull the mean away from the typical
behaviour, we may switch to a more robust statistic — such as the **median**
— to keep the main trend legible. In all cases the percentile bands continue
to show the actual spread of the data regardless of the chosen statistic, and
the aggregation method is indicated in the plot title.
