# Overhead Measurement Experiments

## Test Scenario

### Rationale

Scaphandre's own power consumption adds to the host total. The overhead test
measures this by comparing core domain (or socket) power consumption before and
after starting scaphandre under minimal-noise conditions.

System noise is reduced by freezing non-essential cgroups in addition to the
standard noise-reduction steps (stopping services, disabling ASLR, pinning IRQs,
etc.). The experiment process is moved into an `experiment.scope` cgroup so that
`user.slice` (the desktop, terminal, SSH session) can also be frozen.

### Experiment Flow

Each experiment consists of two phases — a baseline settle without scaphandre,
followed by a settle with scaphandre running:

```
All CPUs capped to min frequency
Non-essential cgroups frozen
│
├── [start] Baseline settle (PRE_SCAPHANDRE s)
│
├── [enable] Scaphandre starts, settle (POST_SCAPHANDRE s)
│
└── [end]
```

Timestamps: `start, enable, end`

No warmup phase is needed since the system is already at thermal equilibrium
from the noise-reduction setup. No stressors are used — the measurement is
purely about the system's idle power stability with and without the tool.

### Key Environment Variables

| Variable | Role |
|---|---|
| `PRE_SCAPHANDRE` | Settle time before starting scaphandre (default: 120) |
| `POST_SCAPHANDRE` | Settle time after starting scaphandre (default: 120) |
| `ESSENTIAL_CGROUPS` | Space-separated list of cgroup names to exclude from freezing (default: `init.scope system.slice user.slice`) |

---

## Plumbing

### Data Directory Structure

```
overhead/data/{SYSTEM}/{tag}/
├── timestamps.csv              Experiment phase timestamps
├── energy.json                 Raw scaphandre output
├── log                         Scaphandre stderr
├── socket/{N}.json             Per-experiment socket-level data
├── host/{N}.json               Per-experiment host-level data
├── consumer/{N}.json           Per-experiment consumer records (empty)
├── overhead/{N}.json           Per-experiment scaphandre overhead
├── cores/{id}/{N}.json         Per-experiment per-core data
├── cores_sum/{N}.json          Sum-of-cores validation
└── old/                        Archived previous runs
```

See `docs/plotting.md` for the common plots (socket, host, consumer, overhead,
cores, cores_sum).

### Metric Reports

`_report_metrics` runs `report_overhead.py` on the `socket/` data to compare
power consumption before and after scaphandre starts:

- **Field**: `core_domain_consumption` (fallback to `consumption` if any record
  has a null core domain value).
- **Metrics**: percentage (core_domain_consumption / consumption × 100), diff
  (after - before in watts), relative (diff / before).
- **Split**: at `enable` column, with `start` as before-column and `end` as
  after-column.

### Cgroup Freezing

This technique is inspired by the **METRION** research paper's approach to
minimising OS noise during power measurement experiments. Non-essential
cgroups are frozen to prevent background activity (daemon wakeups, periodic
timers, desktop processes) from perturbing the power readings.

The script:

1. Creates `/sys/fs/cgroup/experiment.scope` and moves its own process tree
   into it (keeps the script and scaphandre unfrozen; allows freezing
   `user.slice` which contains the terminal and SSH session).
2. Iterates all child cgroups under `/sys/fs/cgroup/`, writing `1` to
   `cgroup.freeze` for every cgroup not in the essential list.
3. After the experiment, writes `0` to thaw all cgroups and removes
   `experiment.scope`.

Essential cgroups (default): `init.scope`, `system.slice`, `user.slice`.

### Consumer Extraction

The standard `extract.sh` pipeline runs after each tag. Since no stressors
are used, `consumer/{N}.json` files will be empty. The `socket/`, `host/`,
`overhead/`, and `cores/` directories are populated as usual.

### Hardware Context

The core domain power consumption (`core_domain_consumption` in the socket
record) is the primary metric. If the hardware does not expose per-domain
power, the script falls back to total socket consumption.
