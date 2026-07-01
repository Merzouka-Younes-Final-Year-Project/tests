# Noise Reduction Techniques

## 1. General Techniques (`common.sh`)

Every experiment script sources `common.sh` and calls `_reduce_noise` before
starting measurements. See `docs/approach.md` §4 for the full list of steps:

- Noisy system services stopped (irqbalance, thermald, cron, NetworkManager,
  bluetooth, avahi-daemon, cups, snapd, ModemManager, etc.)
- Swap disabled (`swapoff -a`)
- Page cache dropped (`drop_caches = 3`)
- ASLR disabled (`randomize_va_space = 0`)
- All CPUs set to `userspace` governor, frequency locked at `$FREQUENCY` MHz
- Turbo boost disabled — driver-aware:
  - `intel_pstate`: `/sys/devices/system/cpu/intel_pstate/no_turbo = 1`
  - `acpi-cpufreq`: `/sys/devices/system/cpu/cpufreq/boost = 0`
  - Verifies via `cpupower frequency-info`; if still active, falls back to MSR
    `IA32_MISC_ENABLE` bit 38 (`rdmsr`/`wrmsr`)
- All hardware IRQs pinned to `IRQ_CPU` via `/proc/irq/*/smp_affinity`
- Screen brightness reduced to 10%
- 10-second settling period before experiments begin

After the experiment, `_restore_noise` reverses all changes: restores ASLR,
re-enables turbo via the same driver-specific path (and clears the MSR disable
bit if the MSR fallback was used), sets `performance` governor at the full
hardware range, restores IRQ affinity to all CPUs, restarts services, and
re-enables swap.

## 2. Script-Specific Techniques

### 2.1 `overhead.sh` — Cgroup Freezing (METRION-inspired)

In addition to the general `_reduce_noise` steps, the overhead experiment
freezes non-essential cgroups to eliminate background OS noise during power
measurement. This technique is inspired by the **METRION** research paper:

1. Iterates all child cgroups under `/sys/fs/cgroup/`, writing `1` to
   `cgroup.freeze` for every group not in the essential list.
2. After the experiment, writes `0` to thaw all cgroups.

Essential cgroups (default): `init.scope`, `system.slice`, `user.slice`.
Because these include `user.slice` (the terminal), the script's own logging
output is not interrupted.

No warmup is performed — the system reaches thermal equilibrium during the
cgroup freeze and noise-reduction setup.

### 2.2 `contention.sh` — Core Frequency Capping

Beyond the general `_reduce_noise`, the contention experiment further caps
**all** cores to the hardware minimum frequency (`HW_FREQ_MIN_MHZ`) with the
`ondemand` governor. This keeps non-experiment cores at a predictable, minimal
power level, reducing background power variability during the contention
measurements. Only the target CPU and its SMT sibling are later exempted from
this cap (this is part of the experiment methodology, not noise reduction).
