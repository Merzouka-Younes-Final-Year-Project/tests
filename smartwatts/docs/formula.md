# Multi-Tag Evaluation (formula.sh)

`formula.sh` is the SmartWatts counterpart of the Scaphandre `formula.sh`: it
evaluates SmartWatts formula variants by running the full `test.sh` pipeline
once per tag and curating the results.

## Test Scenario

### Rationale

Instead of a single configuration, an evaluation may need to compare multiple
SmartWatts formula/configuration variants (different config files, sampling
rates, model parameters) under identical conditions. Each variant is a tag;
each tag gets a complete, self-contained dataset.

### Experiment Flow

For every tag in `TAGS` (currently `smartwatts`):

1. Archive existing `smartwatts/formula/` data and results (via
   `_archive_all_existing`).
2. Run the full `test.sh` pipeline with `N` experiments (noise reduction,
   stack up/down, extraction, plots).
3. Copy `./data/` and `./extracted/` into
   `smartwatts/formula/data/${SYSTEM}/${tag}/`.
4. Regenerate curated plots and metrics into
   `smartwatts/formula/results/${SYSTEM}/${tag}/`.
5. `chown` the results to `$OWNER_USER:$OWNER_GROUP` if set.

The experiment itself is identical to `test.sh` — see `test.md` for the
timeline and timestamps.

### Key Environment Variables

Same as `test.sh` (`SYSTEM`, `WORKLOAD_CPU`, `IDLE_CPUS`, `IRQ_CPU`,
`PRE_STRESS`, `OBSERVATION`, `WARMUP_DURATION`). Adding a new tag means
extending the `TAGS` array and pointing it at a different compose/config
combination.

## Plumbing

### Usage

```bash
./smartwatts/formula.sh 30     # 30 experiments per tag
./smartwatts/formula.sh plot   # regenerate plots + metrics for all tags
```

### Data Layout

```
formula/data/{SYSTEM}/{tag}/        full dataset (timestamps, extracted/, CSV copies, log)
formula/results/{SYSTEM}/{tag}/     curated plots + metrics
├── consumption_host.png
├── consumption_consumer.png
├── consumption_rapl.png
└── metrics
```

### Plots and Metrics

`_run_tag_plots` runs `plot.py` on `host` and `consumer` extractions
(metric `consumption`), plus a `rapl` plot (metric `power_w`) when available.
`_curate_graphs` copies the three named plots into `results/`.

`_report_metrics` writes per-experiment record counts and mean power for both
the consumer and host extractions (via `jq`) into `results/.../metrics`.
