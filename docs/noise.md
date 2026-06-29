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
- Turbo boost disabled (`intel_pstate/no_turbo = 1`)
- All hardware IRQs pinned to `IRQ_CPU` via `/proc/irq/*/smp_affinity`
- Screen brightness reduced to 10%
- 10-second settling period before experiments begin

After the experiment, `_restore_noise` reverses all changes: restores ASLR,
re-enables turbo, sets `performance` governor at full hardware range, restores
IRQ affinity to all CPUs, restarts services, and re-enables swap.

## 2. Script-Specific Techniques

### 2.1 `overhead.sh` — Cgroup Freezing (METRION-inspired)

In addition to the general `_reduce_noise` steps, the overhead experiment
freezes non-essential cgroups to eliminate background OS noise during power
measurement. This technique is inspired by the **METRION** research paper:

1. Creates `/sys/fs/cgroup/experiment.scope` and moves its own process tree
   into it — this allows freezing `user.slice` (terminal, SSH session) while
   keeping the measurement script and scaphandre unfrozen.
2. Iterates all child cgroups under `/sys/fs/cgroup/`, writing `1` to
   `cgroup.freeze` for every group not in the essential list.
3. After the experiment, writes `0` to thaw all cgroups and removes
   `experiment.scope`.

Essential cgroups (default): `init.scope`, `system.slice`, `user.slice`.

No warmup is performed — the system reaches thermal equilibrium during the
cgroup freeze and noise-reduction setup.

### 2.2 `contention.sh` — Core Frequency Capping

Beyond the general `_reduce_noise`, the contention experiment further caps
**all** cores to the hardware minimum frequency (`HW_FREQ_MIN_MHZ`) with the
`ondemand` governor. This keeps non-experiment cores at a predictable, minimal
power level, reducing background power variability during the contention
measurements. Only the target CPU and its SMT sibling are later exempted from
this cap (this is part of the experiment methodology, not noise reduction).
