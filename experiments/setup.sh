#!/bin/bash
set -euo pipefail

# ─────────────────────────────────────────────────────────────────────────────
# setup.sh — Apply or tear down the test environment
#
# Usage:
#   ./setup.sh enable  [--c-state] [--freq]   # default: all three (c-state + freq + irq)
#   ./setup.sh disable [--c-state] [--freq]   # default: all three
#   ./setup.sh reset                           # always restores everything, ignores flags
#
# Flags (enable/disable only, mutually exclusive):
#   --c-state   only apply c-state change
#   --freq      only apply frequency change
#   (no flags)  apply c-state + freq + irq migration
#
# enable  = disable c-states + set freq + pin IRQs to IRQ_CPU
# disable = enable  c-states + reset freq + restore IRQ affinity
# reset   = enable  c-states + reset freq + restore IRQ affinity + restart irqbalance
# ─────────────────────────────────────────────────────────────────────────────

source "$(dirname "$0")/common.sh"

_load_env() {
    local env_file="${BASH_SOURCE[0]%/*}/.env"
    [[ -f "$env_file" ]] || { echo "ERROR: .env not found."; exit 1; }
    source "$env_file"

    for var in IDLE_CPUS IRQ_CPU; do
        [[ -n "${!var:-}" ]] || { echo "ERROR: $var not set in .env"; exit 1; }
    done

    _parse_idle_cpus
    _compute_masks

    local first_cpu="${IDLE_CPU_ARRAY[0]}"
    _read_hw_freq "$first_cpu"
}

_disable_cstates() {
    echo "  Disabling C-states on CPUs: ${IDLE_CPU_ARRAY[*]}"
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set -D 0 2>/dev/null || true
    done
}

_enable_cstates() {
    echo "  Enabling C-states on CPUs: ${IDLE_CPU_ARRAY[*]}"
    for cpu in "${IDLE_CPU_ARRAY[@]}"; do
        cpupower -c "$cpu" idle-set --enable-all 2>/dev/null || true
    done
}

_set_freq() {
    echo "  Setting frequency to ${FREQUENCY} MHz"
    cpupower frequency-set -g userspace -u "${FREQUENCY}MHz" -d "${FREQUENCY}MHz" >/dev/null
}

_reset_freq() {
    echo "  Restoring frequency range: ${HW_FREQ_MIN_MHZ}–${HW_FREQ_MAX_MHZ} MHz"
    cpupower frequency-set -g performance \
        -d "${HW_FREQ_MIN_MHZ}MHz" -u "${HW_FREQ_MAX_MHZ}MHz" >/dev/null 2>/dev/null || true
}

_pin_irqs() {
    echo "  Pinning IRQs to CPU ${IRQ_CPU} (stopping irqbalance)"
    sudo systemctl stop irqbalance 2>/dev/null || true
    for f in /proc/irq/*/smp_affinity; do
        echo "$IRQ_AFFINITY_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
}

_reset_irqs() {
    echo "  Restoring IRQ affinity to all CPUs (restarting irqbalance)"
    for f in /proc/irq/*/smp_affinity; do
        echo "$ALL_CPU_MASK" | sudo tee "$f" >/dev/null 2>/dev/null || true
    done
    sudo systemctl start irqbalance 2>/dev/null || true
}

# ─── Entry point ─────────────────────────────────────────────────────────────

_load_env

ACTION="${1:-}"
[[ "$ACTION" == "enable" || "$ACTION" == "disable" || "$ACTION" == "reset" ]] || {
    echo "Usage: $0 enable|disable [--c-state|--freq]"
    echo "       $0 reset"
    exit 1
}
shift

if [[ "$ACTION" == "reset" ]]; then
    echo "=== Reset ==="
    _enable_cstates
    _reset_freq
    _reset_irqs
    echo "Done."
    exit 0
fi

# Parse flags (mutually exclusive)
DO_CSTATE=false
DO_FREQ=false
DO_ALL=true

while (( $# > 0 )); do
    case "$1" in
        --c-state) DO_CSTATE=true; DO_ALL=false ;;
        --freq)    DO_FREQ=true;   DO_ALL=false ;;
        *) echo "Unknown flag: $1"; exit 1 ;;
    esac
    shift
done

if $DO_CSTATE && $DO_FREQ; then
    echo "ERROR: --c-state and --freq are mutually exclusive."
    exit 1
fi

echo "=== ${ACTION^} ==="

if $DO_ALL || $DO_CSTATE; then
    [[ "$ACTION" == "enable" ]] && _disable_cstates || _enable_cstates
fi

if $DO_ALL || $DO_FREQ; then
    [[ "$ACTION" == "enable" ]] && _set_freq || _reset_freq
fi

if $DO_ALL; then
    [[ "$ACTION" == "enable" ]] && _pin_irqs || _reset_irqs
fi

echo "Done."
