# Archive Configurations & Results

System: **amd** | CPU: **5** (SMT sibling: **1**) | Driver: **acpi-cpufreq** | HW limits: **2200-3905 MHz**

---

## Archives with complete metadata

| Folder | Global Gov | Global Freq (MHz) | Turbo | WL+Adj Gov | WL+Adj Freq (MHz) | C-states | Tag | Rel Error | MAPE | Exp |
|--------|-----------|-------------------|-------|------------|-------------------|----------|-----|-----------|------|-----|
| `20260703_093646` | userspace | 2200-2200 | off | ondemand | 2200-3600 | all enabled | v1 | -1072.45% | 1072.45% | 3 |
| | | | | | | | v_validation | -1563.77% | 1563.77% | 3 |
| `20260703_103205` | userspace | 2200-2200 | off | ondemand | 2200-3600 | **C1 disabled globally** | v1 | -3649.23% | 3649.23% | 2 |
| | | | | | | | v_validation | -2187.85% | 2187.85% | 2 |
| `20260703_122921` | userspace | 2200-2200 | off | ondemand | 2200-3600 | all enabled | v1 | same as 103205 | | |
| | | | | | | | v_validation | same as 103205 | | |
| `20260703_141727` | userspace | 2200-2200 | **on** | ondemand | 2200-3600 | all enabled | v1 | **+4.29%** | **4.29%** | 2 |
| | | | | | | | v_validation | -92.31% | 92.31% | 2 |
| `20260703_144958` | userspace | 2200-2200 | **on** | **performance** | 2200-3600 | all enabled | v1 | **+4.79%** | **4.79%** | 2 |
| | | | | | | | v_validation | -290.01% | 290.01% | 2 |
| `20260703_150759` | userspace | 2200-2200 | **off** (bug) | ondemand | 2200-3600 | all enabled | v1 | -361.16% | 361.16% | 1 |
| | | | | | | | v_validation | -482.99% | 482.99% | 1 |
| `20260703_152924` | userspace | 2200-2200 | **on** | ondemand | 2200-3600 | all enabled | v1 | **+1.49%** | **3.08%** | 2 |
| | | | | | | | v_validation | +5.15% | 85.97% | 2 |

## Archives without runtime metadata (inferred from git history)

| Folder | Commit | Global Gov | Global Freq | Turbo | WL+Adj Gov | WL+Adj Freq | C-states | Tag | Rel Error | MAPE | Exp |
|--------|--------|-----------|-------------|-------|------------|-------------|----------|-----|-----------|------|-----|
| `20260630_122602` | `975d68e` | system default | system default | default | same as global | same | default | v1 | +5387.94% | 7089.41% | 30 |
| `20260630_144555` | `f584841` | system default | system default | default | same as global | same | default | v_test | -3504.41% | 3685.81% | 30 |
| `20260701_050325` | `52091f2` | system default | system default | default | same as global | same | default | v_test | +50.79% | 50.79% | 29 |
| `20260701_094441` | `0f4d09b` | system default | system default | default | same as global | same | default | v1 | -490.64% | 490.64% | 29 |
| `20260701_190303` | `61e3c5f` | system default | system default | default | same as global | same | default | v1 | -490.64% | 490.64% | 29 |
| | | | | | | | | v_test | +50.79% | 50.79% | 29 |
| `20260702_224845` | `24cd37d` | ondemand | 2200-3905 | not touched | same as global | same | enabled | v1 | +176.56% | 176.56% | 1 |
| | | | | | | | | v_validation | +224.82% | 224.82% | 1 |

## Validation.sh policy versions

### Version A (103205) — no turbo, ondemand, C1 disabled
```bash
cpupower frequency-set -g userspace -d "${HW_FREQ_MIN_MHZ}MHz" -u "${HW_FREQ_MIN_MHZ}MHz"
cpupower idle-set -D 0                    # disable C-state 0 globally
cpupower -c ${WL_CPU} frequency-set -g ondemand -d "${MIN}MHz" -u "${MAX}MHz"
cpupower -c ${WL_CPU} idle-set --enable-all  # re-enable on workload core
```

### Version B (141727, 144958) — turbo + ondemand/performance
```bash
cpupower frequency-set -g userspace -d "${MIN}MHz" -u "${MIN}MHz"
cpupower idle-set --enable-all
_enable_turbo_boost                        # 144958: before loop; 141727: after loop
cpupower -c ${WL_CPU} frequency-set -g ondemand|performance -d "${MIN}MHz" -u "${MAX}MHz"
```

### Version C (150759) — buggy: missing turbo call
```bash
cpupower frequency-set -g userspace -d "${MIN}MHz" -u "${MIN}MHz"
cpupower idle-set --enable-all
echo "  Enabling Turbo Boost"             # print only — NO _enable_turbo_boost call
cpupower -c ${WL_CPU} frequency-set -g ondemand -d "${MIN}MHz" -u "${MAX}MHz"
```

### Version D (152924, current) — turbo + ondemand
```bash
cpupower frequency-set -g userspace -d "${MIN}MHz" -u "${MIN}MHz"
cpupower idle-set --enable-all
_enable_turbo_boost
cpupower -c ${WL_CPU} frequency-set -g ondemand -d "${MIN}MHz" -u "${MAX}MHz"
```

## Key findings

1. **Turbo boost is the critical factor** — all runs with `BOOST_STATE=Active: yes` achieve ~3-5% MAPE on v1; without it, error ranges from 176% to 7000%+
2. **Governor choice (ondemand vs performance) has minimal impact on v1** with turbo on (3.08% vs 4.29-4.79%)
3. **C1 disabled** (103205) makes results worse, not better (-3649% vs -1072% for 093646 with same policy minus C1 disable)
4. **v_validation consistently underperforms v1** — the only run where its signed error was close was 152924 (+5.15%), but MAPE remained high due to wild per-experiment variance (+91% / -81%)
5. **Best configuration**: `userspace@min` global → turbo on → `ondemand@min-max` on workload+adjacent cores → all C-states enabled
