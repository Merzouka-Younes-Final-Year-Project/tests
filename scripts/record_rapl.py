#!/usr/bin/env python3
"""Record RAPL package energy continuously at 2s intervals."""
import json
import signal
import sys
import time

RAPL_PATH = "/sys/class/powercap/intel-rapl:0/energy_uj"
MAX_ENERGY_PATH = "/sys/class/powercap/intel-rapl:0/max_energy_range_uj"
INTERVAL = 2

running = True
records = []


def handle_signal(signum, frame):
    global running
    running = False


signal.signal(signal.SIGTERM, handle_signal)
signal.signal(signal.SIGINT, handle_signal)


def main():
    if len(sys.argv) < 2:
        print(f"Usage: {sys.argv[0]} <output_file>", file=sys.stderr)
        sys.exit(1)

    output_path = sys.argv[1]

    max_energy = int(open(MAX_ENERGY_PATH).read())
    prev_uj = int(open(RAPL_PATH).read())
    prev_ts = time.time()

    while running:
        time.sleep(INTERVAL)
        now_uj = int(open(RAPL_PATH).read())
        now_ts = time.time()

        if now_uj < prev_uj:
            delta_uj = (max_energy - prev_uj) + now_uj
        else:
            delta_uj = now_uj - prev_uj

        dt = now_ts - prev_ts
        power_w = delta_uj / dt / 1_000_000

        records.append({
            "timestamp": int(now_ts),
            "power_w": power_w,
            "energy_uj": now_uj,
        })

        prev_uj = now_uj
        prev_ts = now_ts

    with open(output_path, "w") as f:
        json.dump(records, f)


if __name__ == "__main__":
    main()
