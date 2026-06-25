#!/bin/bash
set -euo pipefail

[[ "${1:-}" =~ ^[0-9]+$ ]] || { echo "Usage: $0 <duration_seconds>"; exit 1; }
DURATION=$1

source "$(dirname "${BASH_SOURCE[0]}")/.env"
[[ -n "${WORKLOAD_CPU:-}" ]] || { echo "ERROR: WORKLOAD_CPU is not set in .env"; exit 1; }

taskset -c "${WORKLOAD_CPU}" ../../stress-ng -c 1 -t "${DURATION}s" --taskset "${WORKLOAD_CPU}" --cpu-method prime -q
