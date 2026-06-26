# DVFS Multi-Run Experiment Design

## Rationale
Current DVFS scripts (`energy-diff` mode) compare two frequencies in isolation. We need a multi-run experiment that captures the cumulative effect of high-frequency and low-frequency stressors across multiple runs, with proper PID tracking to separate consumer energy data from raw `energy.json`.

## Timeline

```
|← SETTLE×4 →|← run 1 →|← run 2 →| ... |← run N →|
              ↑ high  idle  low    ↑
         stressor_1        stressor_2
         (max freq)        (50% freq)
         SETTLE sec        SETTLE×2 sec
```

Each run = 3 phases: high-freq stressor → idle → low-freq stressor.

## Configuration (`.env`)

| Variable       | Default | Description                                             |
|----------------|---------|---------------------------------------------------------|
| `SETTLE`       | 30      | Base duration (seconds) for all phases                  |
| `DVFS_RUNS`    | 2       | Number of high→idle→low runs per experiment             |
| `TAGS`         | v_test  | Scaphandre binary tags to compile and test              |

Energy-diff variables (`DVFS_PRE_STRESS`, `DVFS_STEP_DURATION`, `DVFS_POST_STRESS`, `DVFS_ENERGY_DIFF_TAG`) are unchanged — the `--energy-diff` mode is preserved verbatim.

## Experiment flow (per tag)

```
for each tag:
    > high_frequency_pids.txt         # cleared once per tag
    > low_frequency_pids.txt
    for N experiments:
        TS_START = now
        sleep SETTLE×4                # baseline idle
        for DVFS_RUNS runs:
            start stressor (max freq), c-states OFF
            $PID >> high_frequency_pids.txt
            record TS_STRESSOR_1
            sleep SETTLE
            kill stressor
            record TS_STOPPED_1
            sleep SETTLE              # inter-phase idle

            start stressor (50% freq), c-states OFF
            $PID >> low_frequency_pids.txt
            record TS_STRESSOR_2
            sleep SETTLE×2
            kill stressor
            record TS_STOPPED_2
            record TS_END_RUN
        done
        write timestamps row
    done
    kill scaphandre
    ./extract.sh                      # standard extraction
    extract_dvfs_consumers.py         # PID-matched consumer extraction
    ... plotting ...
```

## Timestamps CSV

Dynamic header built from `DVFS_RUNS`:

```
start,stressor_1_run_1,stopped_1_run_1,stressor_2_run_1,stopped_2_run_1,end_run_1, ...,stressor_1_run_{N},...,end_run_{N}
```

One row per experiment.

## PID files

- `./data/high_frequency_pids.txt` — one PID per line, all high-freq stressors across all runs and experiments for the tag
- `./data/low_frequency_pids.txt` — same for low-freq stressors

Cleared at the start of each tag, appended within each run.

## Consumer extraction (`scripts/extract_dvfs_consumers.py`)

Uses the existing `consumer/{N}.json` files from `extract.sh` (which already contains ALL stress-ng consumer records — `extract.sh` line 45 selects all matches, not just the first). The script:

1. Reads `high_frequency_pids.txt` and `low_frequency_pids.txt`
2. For each `consumer/{N}.json` experiment file:
   - Groups records by timestamp
   - For each timestamp group: if a record's PID matches a high-freq PID → populates `high_frequency_consumption` and `high_core_times_proportions`; same for low-freq
   - Emits `{"timestamp", "high_frequency_consumption", "low_frequency_consumption", "high_core_times_proportions", "low_core_times_proportions"}`
   - Writes to `consumers/{N}.json`

Output is a single record per unique timestamp with the two frequency classes side by side (fields are `null` when no matching PID was found at that timestamp).

## Plotting

- **Standard plots** (socket, host, consumer, overhead, cores) — generated as before from `extract.sh` data
- **PID-matched consumer plot** — `plot.py` with `--metrics high_frequency_consumption,low_frequency_consumption` on the `consumers/` directory → `consumption_high_low.png`

All plots curated to `dvfs/results/${SYSTEM}/${tag}/default/`.

## `plot` subcommand

`./dvfs.sh plot [args]` scans `dvfs/data/${SYSTEM}/${tag}/` for any existing mode subdirectories (`energy-diff/`, `default/`, etc.) and re-generates + curates plots for each. Missing directories are skipped gracefully.
