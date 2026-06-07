

mv /home/merzouka/code/projects/pfe/tests/data/consumer/*.json ./data/consumer/old/
mv /home/merzouka/code/projects/pfe/tests/data/socket/*.json ./data/socket/old/

python scripts/plot_averaged_consumption.py --data-dir data --input-dir data/consumer/old --output plots/consumption_consumer_v2.png
python scripts/plot_averaged_consumption.py --data-dir data --input-dir data/socket/old --output plots/consumption_socket_v2.png
