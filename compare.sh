#!/bin/bash

if [ "$(cat /sys/devices/system/cpu/isolated | tr -d '\n')" = "" ] || [ "$(cat /sys/devices/system/cpu/nohz_full | tr -d '\n')" = "" ]; then
    echo "Make sure you set isolcpus and nohz_full in the /etc/default/grub file and ran sudo grub2-mkconfig -o /boot/grub2/grub.cfg and rebooted"
    exit 1
fi

N=${1:-1}
DIVIDER=1


# Time estimate: 2 versions × (N experiments × 300s - 60s inter-experiment gap)
per_version=$(( N * (60 + 180 + 60) / DIVIDER - 60 / DIVIDER ))
total=$(( 2 * per_version ))
echo "Estimated total time: ~$(( total / 60 )) minutes (2 versions × $N experiment(s))"
sleep 3

# Cleanup previous run: archive plots, remove data files, keep binaries
echo "Cleaning up previous results..."
mkdir -p versions/old_plots
for v in 2 1; do
    if [[ -d versions/$v ]]; then
        mkdir -p versions/old_plots/$v
        mv versions/$v/*.png versions/old_plots/$v 2>/dev/null
        rm -f versions/$v/{consumer,socket}/*.json versions/$v/start versions/$v/disabled versions/$v/enabled versions/$v/stressor
    fi
done

# Run each version
for v in 2 1; do
    echo "=== Running version $v ==="

    echo "Cleaning up old data..."
    ./cleanup.sh

    if [[ ! -f versions/v$v ]]; then
        echo "ERROR: versions/v$v not found. Skipping."
        continue
    fi

    cp versions/v$v versions/scaphandre
    chmod +x versions/scaphandre

    ./test.sh $N

    # Save results
    mkdir -p versions/$v/socket versions/$v/consumer
    cp data/start data/disabled data/enabled data/stressor data/energy.json versions/$v/
    cp data/socket/*.json versions/$v/socket/ 2>/dev/null
    cp data/consumer/*.json versions/$v/consumer/ 2>/dev/null

    # Generate plots
    venv/bin/python scripts/plot_averaged_consumption.py --data-dir versions/$v --input-dir versions/$v/socket --output versions/$v/consumption_socket.png
    venv/bin/python scripts/plot_averaged_consumption.py --data-dir versions/$v --input-dir versions/$v/consumer --output versions/$v/consumption_consumer.png

    echo "Version $v done. Results saved to versions/$v/"
done

echo "Comparison complete."
