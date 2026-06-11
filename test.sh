#!/bin/bash

if [ "$(cat /sys/devices/system/cpu/isolated | tr -d '\n')" = "" ] || [ "$(cat /sys/devices/system/cpu/nohz_full | tr -d '\n')" = "" ]; then
    echo "Make sure you set isolcpus and nohz_full in the /etc/default/grub file and ran sudo grub2-mkconfig -o /boot/grub2/grub.cfg and rebooted"
    exit 1
fi

DIVIDER=1

# AI: Add estimate of total test time based on the number of experiments
max_experiments_preview=${1:-1}
per_experiment=$(( (60 + 180 + 60) / DIVIDER ))
between_experiments=$(( 60 / DIVIDER ))
total=$(( max_experiments_preview * per_experiment - between_experiments ))
echo "Estimated total time: ~$(( total / 60 )) minutes (${max_experiments_preview} experiment(s))"
sleep 3

function init_structure {
    if ! [[ -d ./data/consumer ]]; then
        echo "Creating consumer folder..."
        mkdir -p ./data/consumer/
    fi

    if ! [[ -d ./data/socket ]]; then
        echo "Creating socket folder..."
        mkdir -p ./data/socket/
    fi

    echo "Cleaning up timestamp files and energy data..."
    > ./data/start
    > ./data/disabled
    > ./data/enabled
    > ./data/stressor
    > ./data/energy.json
}

function run_single_experiment {
    experiment_index=$1

    echo "=== Experiment $experiment_index ==="

    echo "Starting test..."
    start=$(date +%s)
    echo $start >> ./data/start

    echo "Disabling all C-states..."
    echo $(date +%s) >> ./data/disabled
    cpupower idle-set -D0

    echo "Waiting for $(( 60 / $DIVIDER )) seconds for stabilization"
    sleep $(( 60 / $DIVIDER ))

    echo "Launching main task..."
    echo $(date +%s) >> ./data/stressor
    taskset -c 2 /home/merzouka/code/projects/pfe/tests/stress-ng -c 1 -t "$(( 180 / $DIVIDER ))s" --cpu-method prime -q &

    echo "Waiting for $(( 60 / $DIVIDER )) seconds for stabilization"
    sleep $(( 60 / $DIVIDER ))

    echo "Enabling C-states..."
    echo $(date +%s) >> ./data/enabled
    cpupower idle-set --enable-all

    echo "Waiting for task end..."
    wait -n
    echo "Experiment $experiment_index done."
}

function reduce_noise() {

    echo "=== Minimizing system noise ==="

    sudo powertop --auto-tune
    sudo systemctl stop cron anacron bluetooth NetworkManager wpa_supplicant systemd-timesyncd avahi-daemon 2>/dev/null || true
    echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null

    echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor >/dev/null
    echo 1 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null 2>/dev/null || true

    echo "System tuned. Waiting 10s for settling..."
    echo "Pinning IRQs to CPU 2..."
    for f in /proc/irq/*/smp_affinity; do
        echo 1 | sudo tee $f 2>/dev/null
    done

    sleep 10


    echo "Now run your 2s idle check + RAPL measurement"
}

function restore_noise() {
    echo "=== Restoring system to normal state ==="

    # 1. Restore CPU governor to default (usually schedutil or performance)
    echo "Restoring CPU scaling governor..."
    echo "performance" | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor >/dev/null 2>&1 || true
    echo "→ Governor reset to performance"

    # 2. Re-enable Turbo Boost
    echo "Re-enabling Intel Turbo Boost..."
    if [ -f /sys/devices/system/cpu/intel_pstate/no_turbo ]; then
        echo 0 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo >/dev/null
        echo "→ Turbo Boost re-enabled"
    else
        echo "→ intel_pstate not active (skipped)"
    fi

    # 3. Restart important services
    echo "Restarting common services..."
    sudo systemctl start NetworkManager 2>/dev/null || true
    sudo systemctl start systemd-timesyncd 2>/dev/null || true
    sudo systemctl start bluetooth 2>/dev/null || true
    sudo systemctl start cron 2>/dev/null || true
    sudo systemctl start avahi-daemon 2>/dev/null || true

    # 4. Unmask udev if it was masked
    echo "Unmasking systemd-udevd..."
    sudo systemctl unmask systemd-udevd 2>/dev/null || true
    sudo systemctl start systemd-udevd 2>/dev/null || true

    # 5. Powertop: best effort restore (no perfect undo, but this helps)
    echo "Running powertop to restore some defaults..."
    sudo powertop --auto-tune 2>/dev/null || true   # re-apply "Good" settings (usually safe)

    echo "Restoring IRQ affinity to all CPUs..."
    for f in /proc/irq/*/smp_affinity; do
        echo f | sudo tee $f 2>/dev/null
    done

    echo ""
    echo "=== Undo completed ==="
    echo "You may want to reboot for full cleanliness, but it's not required."
    echo "Current idle % should go back up if you were in a tuned state."
}

max_experiments=$1
if [[ "$1" == "" ]]; then
    max_experiments=1
fi

reduce_noise

echo "Setting CPU Frequency..."
cpupower frequency-set -g performance -u 2000MHz -d 2000MHz

echo "Initializing structure..."
init_structure

echo "Creating necessary directories..."
mkdir -p ./data/consumer/old
mkdir -p ./data/socket/old

echo "Starting energy measurement tool (once for all experiments)..."
./versions/scaphandre -vvvv json --process-regex "^stress-ng.+" --file ./data/energy.json 2>tmp &
scaphandre_pid=$!
echo "Scaphandre started with PID: $scaphandre_pid"
sleep 2  # Give it time to initialize

# Run all experiments with scaphandre running
for i in $(seq 1 $max_experiments); do
    run_single_experiment $i

    if [[ $i -lt $max_experiments ]]; then
        echo "Waiting for $(( 60 / $DIVIDER )) seconds for stabilization"
        sleep $(( 60 / $DIVIDER ))
    fi
done

echo "Stopping energy measurement tool..."
kill $scaphandre_pid 2>/dev/null
wait $scaphandre_pid 2>/dev/null

echo "All experiments complete. Data ready for extraction."

echo "Extracting data..."
./extract.sh


echo "Resetting CPU Frequency..."
cpupower frequency-set -g performance -d 400MHz -u 4100MHz

restore_noise
