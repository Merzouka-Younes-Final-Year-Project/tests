#!/usr/bin/env python3
# ─────────────────────────────────────────────────────────────────────────────
# gen_plan.py — Seeded phase-plan generator for chaos.sh
#
# Generates the full list of phases for a chaos experiment. Given the same
# seed, CPU list and available-frequency list, the plan is identical
# (repeatability is per-host since the frequency pool can differ).
#
# Phase pattern: repeat the block [chaos x K, validation_idle, validation_busy]
# truncated to the phase budget. A validation pair is only emitted when both
# slots fit; leftover slots become chaos phases.
#
# States per CPU per phase:
#   idle                      no worker, C-states enabled, freq = min
#   busy_fixed_cstates_off    worker, C-states disabled, random freq
#   busy_fixed_cstates_on     worker, C-states enabled,  random freq
#   turbo                     worker, ondemand governor, full range,
#                             C-states random, turbo enabled globally
# ─────────────────────────────────────────────────────────────────────────────
import argparse
import json
import random

VALIDATION_TYPES = ("validation_idle", "validation_busy")


def parse_cpus(spec):
    cpus = []
    for token in spec.split(","):
        token = token.strip()
        if not token:
            continue
        if "-" in token:
            start, end = (int(x) for x in token.split("-", 1))
            cpus.extend(range(start, end + 1))
        else:
            cpus.append(int(token))
    return sorted(cpus)


def idle_state():
    return {"state": "idle", "cstates": "enabled", "freq_mhz": None}


def make_busy_state(rng, freqs, state):
    return {
        "state": state,
        "cstates": "disabled" if state == "busy_fixed_cstates_off" else "enabled",
        "freq_mhz": rng.choice(freqs),
    }


def make_turbo_state(rng):
    return {"state": "turbo", "cstates": rng.choice(("enabled", "disabled")), "freq_mhz": None}


def chaos_phase(rng, idx, cpus, freqs, duration):
    cpu_states = {}
    for cpu in cpus:
        state = rng.choice(("idle", "busy_fixed_cstates_off", "busy_fixed_cstates_on", "turbo"))
        if state == "idle":
            cpu_states[cpu] = idle_state()
        elif state == "turbo":
            cpu_states[cpu] = make_turbo_state(rng)
        else:
            cpu_states[cpu] = make_busy_state(rng, freqs, state)
    return {
        "index": idx,
        "type": "chaos",
        "duration": duration,
        "turbo_global": any(s["state"] == "turbo" for s in cpu_states.values()),
        "cpus": cpu_states,
    }


def validation_phases(rng, idx, cpus, freqs, duration):
    """Return the [validation_idle, validation_busy] pair as two phase dicts."""
    idle = {
        "index": idx,
        "type": "validation_idle",
        "duration": duration,
        "turbo_global": False,
        "cpus": {cpu: idle_state() for cpu in cpus},
    }
    busy = {
        "index": idx + 1,
        "type": "validation_busy",
        "duration": duration,
        "turbo_global": False,
        "cpus": {cpu: idle_state() for cpu in cpus},
    }
    target = rng.choice(cpus)
    state = rng.choice(("busy_fixed_cstates_off", "busy_fixed_cstates_on"))
    busy["cpus"][target] = make_busy_state(rng, freqs, state)
    return idle, busy


def build_plan(seed, total_seconds, phase_len, cpus, freqs, interval):
    n_phases = total_seconds // phase_len
    remainder = total_seconds % phase_len
    rng = random.Random(seed)

    phases = []
    idx = 0
    while idx < n_phases:
        # K chaotic phases (or as many as the budget allows)
        for _ in range(interval):
            if idx >= n_phases:
                break
            duration = phase_len + (remainder if idx == n_phases - 1 else 0)
            phases.append(chaos_phase(rng, idx, cpus, freqs, duration))
            idx += 1
        # Validation pair, only when both slots fit
        if idx + 1 < n_phases:
            idle_phase, busy_phase = validation_phases(rng, idx, cpus, freqs, phase_len)
            phases.append(idle_phase)
            phases.append(busy_phase)
            idx += 2

    return {
        "seed": seed,
        "total_seconds": total_seconds,
        "phase_len": phase_len,
        "validation_interval": interval,
        "cpus": cpus,
        "freqs_mhz": freqs,
        "phases": phases,
    }


def print_summary(plan):
    print(f"SEED={plan['seed']}  total={plan['total_seconds']}s  "
          f"phase_len={plan['phase_len']}s  interval={plan['validation_interval']}")
    print(f"CPUs={plan['cpus']}  freqs_mhz={plan['freqs_mhz']}")
    for phase in plan["phases"]:
        desc = ", ".join(
            f"cpu{c}:{st['state']}" + (f"@{st['freq_mhz']}" if st["freq_mhz"] else "")
            for c, st in phase["cpus"].items()
        )
        turbo = "turbo=on" if phase["turbo_global"] else "turbo=off"
        print(f"  phase {phase['index']:<3} {phase['type']:<16} {phase['duration']:>3}s  {turbo:<9} | {desc}")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--seed", type=int, required=True)
    ap.add_argument("--total-seconds", type=int, required=True)
    ap.add_argument("--phase-len", type=int, required=True)
    ap.add_argument("--cpus", required=True)
    ap.add_argument("--freqs", required=True)
    ap.add_argument("--interval", type=int, default=3)
    ap.add_argument("--output")
    ap.add_argument("--summary", action="store_true")
    args = ap.parse_args()

    cpus = parse_cpus(args.cpus)
    freqs = [int(f) for f in args.freqs.split(",") if f]
    if not cpus:
        ap.error("empty CPU list")
    if not freqs:
        ap.error("empty frequency list")
    if args.phase_len < 5:
        ap.error("--phase-len must be >= 5")
    if args.total_seconds < args.phase_len:
        ap.error("--total-seconds must be >= --phase-len (need at least one phase)")

    plan = build_plan(args.seed, args.total_seconds, args.phase_len, cpus, freqs, args.interval)

    if args.output:
        with open(args.output, "w") as f:
            json.dump(plan, f, indent=1)
    if args.summary:
        print_summary(plan)


if __name__ == "__main__":
    main()
