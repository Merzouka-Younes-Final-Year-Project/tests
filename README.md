# About
This repository hosts tests for validating energy measurement and CPU C-state management approaches.

## Workflow

### 1. Running Experiments
Run multiple experiments with energy measurement:
```bash
./test.sh 5  # Run 5 experiments
```

The script will:
- Start Scaphandre energy measurement tool
- Disable C-states
- Wait 60 seconds for stabilization
- Launch stress-ng workload
- Wait 60 seconds
- Re-enable C-states
- Stop Scaphandre
- Run next experiment

**Outputs:**
- `data/start`: Start timestamp for each experiment
- `data/disabled`: Elapsed time when C-states were disabled
- `data/stressor`: Elapsed time when stress-ng started
- `data/enabled`: Elapsed time when C-states were re-enabled
- `data/energy.json`: Raw energy measurements from Scaphandre

### 2. Extracting Data
After running experiments, the script automatically calls `extract.sh` which:
- Archives previous experiment files to `data/consumer/old` and `data/socket/old`
- Extracts socket and consumer data from the raw energy measurements
- Saves extracted data to `data/consumer/` and `data/socket/` directories

### 3. Plotting Averaged Results
Generate averaged plots from multiple experiments:

**For socket consumption:**
```bash
python scripts/plot_averaged_consumption.py --data-dir data --input-dir data/socket --output plots/consumption_socket.png
```

**For consumer consumption:**
```bash
python scripts/plot_averaged_consumption.py --data-dir data --input-dir data/consumer --output plots/consumption_consumer.png
```

**For old/archived experiments:**
```bash
python scripts/plot_averaged_consumption.py --data-dir data --input-dir data/socket/old --output plots/consumption_socket_old.png
```

The plot script will:
- Read start timestamps from `data/start`
- Apply timeslide (convert absolute timestamps to elapsed time)
- Average measurements across all experiments
- Draw vertical lines for event times (disabled, stressor start, enabled)
- Show averaged times in the legend
