# Timing Refactor — `test.sh`

## Motivation

The original script used a single `STABILIZE` constant for every sleep, which
conflated structurally different phases. This made it impossible to tune them
independently, and the experiment had no post-stressor observation window at
all. This refactor introduces a minimal two-constant model that maps directly
to the intended observation intent.

---

## Old constants

| Constant           | Value  | Role                                              |
|--------------------|--------|---------------------------------------------------|
| `STABILIZE`        | 60 s   | Pre-stress idle, inter-window, inter-experiment   |
| `STRESS_DURATION`  | 180 s  | Total stressor runtime                            |
| `WARMUP_DURATION`  | 300 s  | CPU warm-up before experiments                    |

`STABILIZE` was doing triple duty. There was no post-stressor window.
`STRESS_DURATION` was an independent constant with no structural relationship
to `STABILIZE`.

---

## New constants

| Constant           | Value  | Role                                              | Source  |
|--------------------|--------|---------------------------------------------------|---------|
| `PRE_STRESS`       | 60 s   | Idle window before stressor starts AND after it stops | `.env` |
| `OBSERVATION`      | 60 s   | Each of the three in-stress observation windows   | `.env`  |
| `WARMUP_DURATION`  | 300 s  | CPU warm-up before experiments (unchanged)        | `.env`  |
| `STRESS_DURATION`  | —      | **Derived**: `OBSERVATION * 3`. Not set manually. | script  |

All timing variables are now sourced from `.env` alongside the CPU topology
variables. Previously only topology variables were in `.env`; timing defaults
were hardcoded in the script with no override path.

---

## Per-experiment timeline

```
|<-- PRE_STRESS -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- OBSERVATION -->|<-- PRE_STRESS -->|
idle               stressor starts     C-states OFF        C-states ON         stressor killed    idle
```

Each window observes a distinct system state:

| Window            | Duration      | What is observed                                    |
|-------------------|---------------|-----------------------------------------------------|
| Pre-stress idle   | `PRE_STRESS`  | System at natural idle — baseline                   |
| Post-start        | `OBSERVATION` | How the stressor affects energy                     |
| Post-disable      | `OBSERVATION` | Effect of blocking C-states on idle cores           |
| Post-enable       | `OBSERVATION` | Recovery: idle cores return to C-state behaviour    |
| Post-stop idle    | `PRE_STRESS`  | System returns to initial idle state                |

The stressor is **explicitly killed** after `OBSERVATION * 3`. The pre-stress
and post-stop windows are symmetric by design — they observe the same idle
state, so equal durations make them directly comparable.

---

## Inter-experiment sleep

Removed. The `PRE_STRESS` window at the start of each experiment and the
`PRE_STRESS` window at the end of the previous experiment together serve as
the rest period between runs (effectively `2 × PRE_STRESS = 120 s`), which
exceeds the one-minute lower bound recommended by Cruz (2021).

---

## Timestamps CSV

Added a `post_stop` column to `timestamps.csv`:

```
start, stressor, disabled, enabled, stopped, post_stop
```

This allows downstream plot and analysis scripts to segment the post-stressor
window independently.

---

## Total time estimate (N=30)

| Configuration | Per experiment        | Total (N=30, warmup once) |
|---------------|-----------------------|---------------------------|
| Old           | 60+180+60+60 = 360 s  | 300 + 30×360 ≈ **3.1 h**  |
| New           | 60+180+60 = 300 s     | 300 + 30×300 ≈ **2.6 h**  |

*Old total accounts for inter-experiment `STABILIZE` (60 s × 29 gaps) and
three `STABILIZE` sleeps per experiment. New total has no inter-experiment
sleep and the post-stop window replaces it.*

---

## `.env` additions

Add the following to your `.env` (and `.env.example`):

```bash
# ── Timing ───────────────────────────────────────────────────────────────────
# Idle observation window before stressor starts and after it stops.
PRE_STRESS=60

# Duration of each of the three in-stress observation windows.
# STRESS_DURATION is derived automatically as OBSERVATION * 3.
OBSERVATION=60

# CPU warm-up duration before experiments begin (results discarded).
WARMUP_DURATION=300
```
