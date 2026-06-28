# DVFS Experiments

## Test Scenario

### Energy-Diff: Rationale

The energy-diff experiment provides an empirical proof that higher CPU frequencies
consume detectably more energy than lower frequencies, even when the higher-frequency
phase runs for a shorter duration. Aggregating per-phase measurements to energy
highlights the failure mode of CPU-time-based attribution: a model that assigns
power proportionally to execution time would attribute more energy to the longer,
lower-frequency phase, directly contradicting the physical measurement.

### Validation: Rationale

CPU-time-based attribution is blind to frequency changes. A naive sequential design
that runs a high-frequency phase followed by a low-frequency phase would still show
the power change in the host-level RAPL reading — the model detects it because the
*input* changed, not because the attribution is correct.

The real failure mode emerges in production sampling: the tool observes only
aggregate power and must distribute it to processes based on CPU time. It cannot
track shifts in the underlying input power. The test replicates this condition by
setting the scaphandre sampling interval (`SETTLE × 4`) long enough to span both
phases and the idle gap between them. This forces attribution to rely purely on
execution information rather than observed input changes.

A further complication is that Linux removes entries for exited processes between
sampling intervals. If the stressors were killed and restarted per phase, scaphandre
would lose track of them. The experiment therefore uses **long-lived stress-ng
processes** controlled via `SIGSTOP` / `SIGCONT` — they start once, scaphandre
registers them during an initial settle period, and they remain visible in the
process table throughout all phases.

Each stressor is pinned to its own core (`DVFS_HIGH_CPU` and `DVFS_LOW_CPU`) to
reduce interference and simplify PID tracking.

### Alternative Approaches Considered

**Concurrent (SMT-style) approach.** Both stressors run simultaneously on separate
cores, each at a different frequency. RAPL reports a single aggregate power value.
CPU-time attribution assigns equal weight to both processes (equal execution time),
while a DVFS-aware method assigns significantly more to the high-frequency one.
This setup is substantially simpler but requires per-core frequency control. On the
Intel I3 test system the CPU package has a single voltage rail — `cpupower` reports
different settings per core but the hardware silently ignores them.

**Frequency-sweep approach.** One core steps its frequency down while another
steps up with equal jumps, keeping the total RAPL power constant. CPU-time
attribution reports equal power (equal execution time), while a DVFS-aware method
tracks the shifts. The same hardware limitation (single voltage rail) prevents
this approach.

Both alternatives explain why the sequential SIGSTOP/SIGCONT design was chosen: it
works within the constraints of single-voltage-rail hardware while still forcing
attribution to rely on execution information rather than observed input changes.

### Validation Experiment Flow

The flow below describes a single experiment. Multiple experiments (N) run
sequentially per tag; each starts with its own long-lived stressor pair.

```
Scaphandre starts (sample interval = SETTLE × 4)
│
├── 2s init
│
├── Long-lived stress-ng starts on DVFS_HIGH_CPU and DVFS_LOW_CPU
│
├── DVFS_PRE_SCAPHANDRE settle (stressors register with scaphandre)
│
├── [0] Registration baseline: both stressors run (SETTLE × 8)
│
├── Both stopped at TS_START
│
├── DVFS_RUNS loop:
│   ├── [run.N.1] High phase: DVFS_HIGH_CPU at max freq (SETTLE)
│   │             DVFS_LOW_CPU stopped
│   ├── [run.N.2] Idle: both stopped (SETTLE)
│   └── [run.N.3] Low phase: DVFS_LOW_CPU at half freq (SETTLE × 2)
│                 DVFS_HIGH_CPU stopped
│
├── Stressors killed
│
└── extract.sh + _extract_dvfs_consumers
```

The registration baseline (`SETTLE × 8`) is not included in the timestamp CSV.
Timestamps start at `TS_START` (both stopped) and cover only the DVFS_RUNS loop.

### Energy-Diff Experiment Flow

Single experiment per run, stressors are killed between phases (no SIGSTOP/SIGCONT):

```
Pre-stress idle (DVFS_PRE_STRESS)
│
├── Phase 1: max frequency, DVFS_STEP_DURATION seconds on WORKLOAD_CPU
├── Rest (DVFS_STEP_DURATION)
├── Phase 2: half frequency, DVFS_STEP_DURATION × 2 seconds on WORKLOAD_CPU
│
└── Post-stress idle (DVFS_POST_STRESS)
```

Timestamps: `start, stressor_1, stopped_1, stressor_2, stopped_2, end`

### Key Environment Variables

| Variable | Role |
|---|---|
| `SETTLE` | Base duration for all phases (seconds) |
| `DVFS_RUNS` | Number of high→idle→low cycles per experiment |
| `DVFS_HIGH_CPU` | Core that runs at max frequency during high phases |
| `DVFS_LOW_CPU` | Core that runs at half frequency during low phases (defaults to first idle CPU) |
| `DVFS_PRE_SCAPHANDRE` | Settle time before scaphandre starts (stressors registering) |
| `DVFS_STEP_DURATION` | Per-phase stress duration in energy-diff mode |
| `DVFS_PRE_STRESS` / `DVFS_POST_STRESS` | Idle before / after stressors in energy-diff mode |

---

## Plumbing

### Data Directory Structure

```
dvfs/data/{SYSTEM}/{tag}/{mode}/
├── timestamps.csv         Experiment phase timestamps
├── energy.json            Raw scaphandre output (all timestamps)
├── log                    Scaphandre stderr
├── socket/{N}.json        Per-experiment socket-level data
├── host/{N}.json          Per-experiment host-level data
├── consumer/{N}.json      Per-experiment stress-ng consumer records
├── overhead/{N}.json      Per-experiment scaphandre overhead
├── cores/{id}/{N}.json    Per-experiment per-core data
├── cores_sum/{N}.json     Sum-of-cores validation
├── consumers/{N}.json     PID-matched high/low frequency records (validation mode only)
├── high_frequency_pids.txt
├── low_frequency_pids.txt
└── old/                   Archived previous runs
```

See `docs/plotting.md` for the common plots (socket, host, consumer, overhead,
cores, cores_sum).

### Experiment-Specific Plots

| Plot | Source | Description |
|---|---|---|
| `consumption_high_low.png` | `consumers/` via `plot.py` — metrics `high_frequency_consumption, low_frequency_consumption` | Directly compares the two frequency regimes per timestamp. The gap between the traces is the validation signal. |
| `experiment_results.png` | `dvfs_plot.py energy-diff` | Bar chart comparing energy (power × time) at max frequency vs half frequency. Only generated in energy-diff mode. |

### Consumer Extraction

Per-experiment post-processing that reads start/end timestamps from
`timestamps.csv`, loads PID arrays from `high_frequency_pids.txt` /
`low_frequency_pids.txt`, and streams `energy.json` through a jq filter to
produce `consumers/{N}.json`. The output contains `high_frequency_consumption`
and `low_frequency_consumption` per timestamp (null when the corresponding PID
is not found in the consumer list).

### Hardware Context

Tested on an **Intel I3 system** with a **single voltage rail** — per-core
frequency settings reported by `cpupower` are silently ignored by the hardware.
This constraint motivated the sequential SIGSTOP/SIGCONT design.
