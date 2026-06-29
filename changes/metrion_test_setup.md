# METRION Paper: Error Validation & Test Setup

## Hardware Platform
- **2× Intel Xeon Silver 4110** CPUs (8 physical cores each, SMT factor 2)
- **384 GB DDR4 ECC** memory
- **Ubuntu 24.04.3 LTS** with Linux **6.8.0-85-generic**
- CPU governor: **ondemand**, turbo **enabled**

## Experimental Conditions
- All nonessential **cgroups frozen** (only workload + measurement tool run)
- Each experiment run **3 times**

## Ground-Truth Measurement (two-step)
1. **Idle power**: Read RAPL counters before/after a **60-second idle** period → energy diff / 60s
2. **Active energy**: Read RAPL counters immediately before/after workload execution → subtract idle energy (idle power × runtime)

## Workloads (from `stress-ng`)
| Workload | Stressor | Ops |
|---|---|---|
| CPU | `cpu-method int32` | 2,000,000 |
| Memory | `stream` | 200,000 |
| Combined | both simultaneously | same as above |

## Error Metric
**MAPE** (Mean Absolute Percentage Error) — evaluated across three dimensions:
- **Attribution accuracy**: per-component (CPU/DRAM)
- **Stability**: across the 3 workload types
- **Comparative accuracy**: vs. **Scaphandre** and **EnergAt** (DEEP-Mon excluded as unmaintained)

## Results
- **CPU energy MAPE**: avg 9.5% (best 4.2% on CPU workload, worst 13.8% on Memory workload)
- **DRAM energy MAPE**: ~16% on memory-heavy workloads, 95.6% on CPU-only workload
- **Runtime overhead**: Metrion +21.1%, Scaphandre +9.2%, EnergAt +6.5%
