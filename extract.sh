#!/bin/bash

echo "[
$(cat ./data/energy.json | jq '{id: .sockets.[0].id, consumption: .sockets.[0].consumption, timestamp: .sockets.[0].timestamp}' | sed '$!s/}$/},/g' 2> /dev/null)
]" > ./data/socket.json

echo "[
$(cat ./data/energy.json | jq '.consumers.[] | select(.exe | contains("stress-ng"))' | sed '$!s/}$/},/g')
]" > ./data/consumer.json
