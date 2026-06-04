# Plot consumption script

Create and use a virtual environment, install dependencies, and run the plotting script.

Commands (Linux):

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install --upgrade pip
pip install -r requirements.txt
python scripts/plot_consumption.py --input data/consumer.json --enabled data/enabled --disabled data/disabled --output plots/consumption.png
```

The script will write `plots/consumption.png` by default. The caption in the plot mentions the CPU frequency (2GHz).
