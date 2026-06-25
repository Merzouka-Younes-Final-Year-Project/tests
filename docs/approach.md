# Testing Approach — Energy Measurement with Scaphandre

## 1. Context and Goal

The goal of these experiments is to evaluate the energy measurement accuracy of [Scaphandre](https://github.com/hubblo-org/scaphandre), a power consumption monitoring tool for Linux. Specifically, the work investigates:

1. **Formula evaluation** — how different internal estimation formulas in Scaphandre affect measurement accuracy.
2. **Version comparison** — whether a modified version of Scaphandre produces more accurate or consistent readings than the original.

Energy measurements are taken while a controlled CPU workload runs and while CPU C-states (power-saving idle states) are toggled on and off on idle cores. This allows us to observe whether the tool correctly captures the energy impact of C-state transitions.

---

## 2. Test Machine

| Component | Details |
|-----------|---------|
| CPU | AMD Ryzen 3 3100 — 4 physical cores / 8 logical threads (SMT) |
| CPU frequency range | 2200 MHz – 3905 MHz |
| Locked experiment frequency | **2800 MHz** (set via `cpupower`, prevents thermal-driven frequency variation) |
| RAM | 16 GiB (15 GiB usable) |
| Swap | 8 GiB (zram) |
| Storage | 1.8 TB HDD (HITACHI HUA723020ALA640) + 112 GB SSD (ADATA SU650) |
| OS | Fedora Linux 44 (Workstation Edition) |
| Kernel | 7.0.12-201.fc44.x86_64 |
| Virtualization | AMD-V (bare metal, no hypervisor) |

### CPU Topology Configuration (`.env`)

The test scripts use a dedicated role assignment to avoid cross-core interference:

| Variable | Value | Role |
|----------|-------|------|
| `WORKLOAD_CPU` | 1 | The single logical CPU running the stress-ng stressor |
| `IDLE_CPUS` | 2,3,5,6,7 | Logical CPUs held idle; their C-states are toggled during experiments |
| `IRQ_CPU` | 0 | All hardware IRQs are pinned here to prevent interrupt noise on other cores |
| `SYSTEM` | `amd` | Hardware identifier used in output directory paths |

> **Note:** The workload core (CPU 1) should ideally be isolated from the Linux scheduler using the `isolcpus` and `nohz_full` kernel boot parameters to eliminate OS-scheduler interference. The scripts verify this at startup and abort if it is not configured.

---

## 2b. Test Machine (Intel Laptop)

| Component | Details |
|-----------|---------|
| CPU | Intel Core i3-10110U — 2 physical cores / 4 logical threads (HT) |
| CPU frequency range | 400 MHz – 4100 MHz |
| Locked experiment frequency | **2000 MHz** (set via `cpupower`) |
| RAM | 7.5 GiB |
| Swap | 7.5 GiB (zram) + 3.7 GiB (partition) |
| Storage | 931.5 GB HDD (WDC WD10SPZX-08Z10) + 476.9 GB NVMe SSD (Vi3000 Internal PCIe NVMe M.2 SSD 512GB) |
| OS | Fedora Linux 43 (Workstation Edition) |
| Kernel | 7.0.9-105.fc43.x86_64 |
| Virtualization | Intel VT-x (bare metal, no hypervisor) |

### CPU Topology Configuration (`.env`)

| Variable | Value | Role |
|----------|-------|------|
| `WORKLOAD_CPU` | 2 | The single logical CPU running the stress-ng stressor |
| `IDLE_CPUS` | 1,3 | Logical CPUs held idle; their C-states are toggled during experiments |
| `IRQ_CPU` | 0 | All hardware IRQs are pinned here |
| `SYSTEM` | `intel` | Hardware identifier used in output directory paths |

> **Note:** With only 4 logical CPUs, core 3 (HT sibling of core 2, the workload core) is included in `IDLE_CPUS`. This means C-state toggling affects a sibling thread of the active workload core.

---

## 3. Measurement Tool: Scaphandre

Scaphandre reads CPU energy counters (RAPL — Running Average Power Limit, via MSR registers) and attributes consumption to individual processes. It is run in `json` mode, which streams time-series power readings to a JSON file. It is configured to capture only the stress-ng process and itself:

```
scaphandre json --process-regex "^stress-ng.+|scaphandre" --file data/energy.json
```

The raw JSON output is later parsed by `extract.sh` into per-metric JSON files (socket, consumer/process, host, overhead, per-core).

---

## 4. Noise Reduction

Before every experiment run, the scripts apply a systematic set of noise-reduction measures to improve measurement reproducibility:

- **Noisy system services are stopped** — this includes `irqbalance`, `thermald`, `NetworkManager`, `bluetooth`, `cron`, `avahi-daemon`, `snapd`, `systemd-timesyncd`, and others that cause background CPU wakeups or frequency changes.
- **IRQ affinity is pinned** — all hardware interrupts are routed exclusively to `IRQ_CPU` (CPU 0), keeping the workload and idle cores free of interrupt-driven wakeups.
- **Swap disabled** (`swapoff -a`) — prevents the swap daemon (kswapd) from introducing background CPU/memory noise; restored via `swapon -a` after the run.
- **Intel uncore frequency pinned to maximum** — if the `intel_uncore_frequency` sysfs interface is present, the min and max uncore frequency are clamped to the hardware maximum, eliminating power variance from the DRAM controller, ring bus, and other uncore components. Automatically detected; noop on AMD.
- **CPU governor set to `performance`** — disables dynamic frequency scaling on all cores.
- **Turbo boost disabled** — prevents the CPU from exceeding the locked frequency.
- **Workload core frequency locked** to `FREQUENCY` (2800 MHz) — ensures the stressor always runs at the same frequency, making energy readings directly comparable across experiments.
- **Page cache dropped** (`/proc/sys/vm/drop_caches`) and ASLR disabled — reduces memory-related variation between runs.
- **10-second settling period** after applying the above changes, before experiments begin.

All services are restored after the run completes.

---

## 5. Per-Experiment Timeline

Each experiment follows a fixed 5-window structure. The timing constants are:

| Constant | Value | Meaning |
|----------|-------|---------|
| `PRE_STRESS` | 60 s | Idle observation before the stressor starts; reused symmetrically after it stops |
| `OBSERVATION` | 60 s | Duration of each of the three in-stress observation windows |
| `STRESS_DURATION` | 180 s | **Derived automatically** as `OBSERVATION × 3`; not set manually |
| `WARMUP_DURATION` | 300 s | CPU warm-up run before experiments (results discarded) |

```
|<-- PRE_STRESS (60s) -->|<-- OBSERVATION (60s) -->|<-- OBSERVATION (60s) -->|<-- OBSERVATION (60s) -->|<-- PRE_STRESS (60s) -->|
idle baseline            stressor starts            C-states DISABLED         C-states RE-ENABLED       stressor killed         idle
```

Each window captures a distinct system state:

| Window | Duration | What is observed |
|--------|----------|-----------------|
| Pre-stress idle | 60 s | Natural idle baseline — no workload, C-states active |
| Post-start | 60 s | Energy impact of the stressor on the active core; idle cores still free to use C-states |
| Post-C-state disable | 60 s | Effect of forcing idle cores to stay in C0 (no power-saving) |
| Post-C-state enable | 60 s | Recovery: idle cores allowed back into C-states while stressor still runs |
| Post-stop idle | 60 s | System returns to baseline; symmetric with the pre-stress window |

The stressor is **explicitly killed** after `OBSERVATION × 3` seconds (180 s), rather than relying on its own timeout, to ensure a clean post-stop observation window.

### Timestamps

For every experiment, six Unix timestamps are recorded into `data/timestamps.csv`:

```
start, stressor, disabled, enabled, stopped, post_stop
```

These are used by the plotting script to draw vertical reference lines on the time-series graphs, and to average event times across multiple experiments.

### Warmup

Before the first experiment in any run, a 300-second CPU warm-up is performed using the same `stress-ng --cpu-method prime` workload on the workload core. This brings the CPU to a stable thermal state and populates instruction caches. The warmup data is discarded.

### Inter-experiment rest

There is no explicit sleep between consecutive experiments. Instead, the 60-second `PRE_STRESS` window at the start of the next experiment and the 60-second `POST_STRESS` window at the end of the previous one together form a 120-second rest period, which exceeds the minimum inter-experiment rest recommended in the literature (Cruz, 2021).

---

## 6. Script Overview

### `test.sh` — Single-formula experiment runner

`test.sh` is the core script. It runs N back-to-back experiments using whatever binary is currently at `bin/scaphandre`, and produces energy plots.

**Usage:**
```bash
./test.sh 30        # run 30 experiments
./test.sh plot      # regenerate plots from existing data
```

**Pipeline per invocation:**
1. Load `.env` configuration and validate topology variables.
2. Check kernel prerequisites (`isolcpus`, `nohz_full`).
3. Apply noise reduction.
4. Run 5-minute CPU warmup.
5. Start Scaphandre (one instance for the entire run).
6. Execute N experiments back-to-back.
7. Stop Scaphandre.
8. Call `extract.sh` to parse raw JSON into per-metric files.
9. Restore system state.
10. Generate plots.

**Outputs** (`data/`):
- `timestamps.csv` — one row per experiment with the 6 event timestamps
- `energy.json` — raw Scaphandre output
- `socket/`, `consumer/`, `host/`, `overhead/`, `cores/*/` — extracted per-metric JSON files (one per experiment)
- `consumption_socket.png`, `consumption_consumer.png`, `consumption_host.png`, `consumption_overhead.png` — averaged time-series plots with event markers

**Time estimate (N=30):** ~2.6 hours (300 s warmup + 30 × 300 s experiments)

---

### `formula.sh` — Multi-formula evaluation pipeline

`formula.sh` evaluates multiple Scaphandre builds — each corresponding to a different internal energy attribution formula — by running the full `test.sh` pipeline for each one and saving results in separate directories.

**Usage:**
```bash
./formula.sh 30       # run 30 experiments per formula tag
./formula.sh plot     # regenerate plots only
```

**Formulas under evaluation** (active tags):
- `v_active_aperf_aperf_div_mperf`
- `v_active_aperf`
- `v_active_ipc_aperf_aperf_div_mperf`
- `v_enhanced_ipc_aperf_aperf_div_mperf`

Each tag corresponds to a Git tag in the Scaphandre source repository. If the compiled binary for a tag is not already present in `bin/`, `formula.sh` automatically checks out that tag, compiles it with `cargo build --release`, and saves the binary.

**Pipeline per tag:**
1. Archive any existing data for that tag.
2. Copy the tag's binary to `bin/scaphandre` (saving and restoring the original on exit).
3. Call `./test.sh N` — runs the full experiment pipeline.
4. Copy results to `formula/data/<SYSTEM>/<tag>/`.
5. Generate plots.
6. Curate key plots (host, socket, consumer, overhead, workload core, one idle core) into `formula/results/<SYSTEM>/<tag>/`.
7. Run `report_error.py` to compute error metrics and save to `formula/results/<SYSTEM>/<tag>/metrics`.

**Outputs** (`formula/`):
- `formula/data/amd/<tag>/` — full dataset per tag (same structure as `data/`)
- `formula/results/amd/<tag>/` — curated plots + metrics file
- `formula/archive/amd/<tag>/<timestamp>/` — automatically archived previous runs

**Time estimate (N=30, 4 tags):** ~10.4 hours

---

### `compare.sh` — Two-version head-to-head comparison

`compare.sh` compares exactly two Scaphandre builds (`bin/v1` and `bin/v2`) using a **randomised interleaved schedule** to mitigate thermal and idle-history bias between versions.

**Usage:**
```bash
./compare.sh 30       # run 30 experiments per version (recommended)
./compare.sh plot     # regenerate plots only
```

**Randomised schedule:** Rather than running all N experiments of version 1 then all N of version 2, `compare.sh` builds a shuffled sequence of `N` v1 slots and `N` v2 slots (e.g. `[1,2,1,1,2,...]`) using a fixed random seed (default `SEED=42` for reproducibility). Each version still runs its experiments with the same Scaphandre instance open for the full block, but the order in which the two version blocks appear in real time is shuffled. This means that if the system is slightly warmer at minute 60 than at minute 0, both versions are equally likely to be measured in the warm and cool periods.

**Pipeline per version:**
1. Run CPU warmup.
2. Reset data directory.
3. Apply noise reduction.
4. Start the appropriate Scaphandre binary.
5. Run N experiments (in the pre-computed global slot order).
6. Stop Scaphandre, extract data, copy results to `versions/<v>/`.
7. Restore system state.

After both versions complete, plots are generated for `versions/1/` and `versions/2/`.

**Outputs** (`versions/`):
- `versions/1/` and `versions/2/` — full datasets (same structure as `data/`)
- `versions/<v>/consumption_{socket,consumer,host,overhead}.png` — averaged plots
- `versions/<v>/cores/*/consumption.png` — per-core plots
- `versions/archive/<timestamp>/` — previous run archived before overwrite

**Time estimate (N=30):** ~5.2 hours (2 versions × [300 s warmup + 30 × 300 s experiments])

> The scripts enforce N ≥ 30 for statistically reliable results, and display a warning if a smaller N is used.

---

## 7. Data Flow Summary

```
test.sh / formula.sh / compare.sh / dvfs/test.sh
        │
        ├── bin/scaphandre  ──►  data/energy.json  (raw JSON stream)
        │
        └── extract.sh  ──►  data/socket/*.json
                              data/consumer/*.json
                              data/host/*.json
                              data/overhead/*.json
                              data/cores/<id>/*.json
                                    │
                                     └── ../scripts/plot.py  ──►  consumption_*.png
                                     └── ../scripts/report_error.py  ──►  metrics file
```

---

## 8. Timing Design Rationale

The timing structure was deliberately refactored from an earlier design that used a single `STABILIZE=60s` constant for all sleep phases. The problems with that approach were:

- `STABILIZE` was simultaneously serving as the pre-stress idle window, the inter-window sleep, and the inter-experiment rest — three structurally different phases with different purposes.
- `STRESS_DURATION` (180 s) had no structural relationship to `STABILIZE` — it was a separate hardcoded constant.
- There was no post-stressor observation window; the system was never given time to return to idle while still being measured.

The current design addresses all of these:

- `PRE_STRESS` and `OBSERVATION` are distinct, independently tunable constants.
- `STRESS_DURATION` is derived as `OBSERVATION × 3`, making the stress and observation structure self-consistent.
- A symmetric `POST_STRESS` window (equal to `PRE_STRESS`) is now included, allowing the post-stressor return to idle to be measured and compared directly against the pre-stress baseline.
- All timing parameters are set in `.env` — there are no hardcoded timing values in the scripts.

| Configuration | Per-experiment time | Total (N=30, warmup once) |
|---------------|--------------------|-----------------------------|
| Old design | 360 s | ~3.1 h |
| Current design | 300 s | ~2.6 h |
