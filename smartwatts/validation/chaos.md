I want to create a `chaos.sh` script that is similar in nature to ./general.sh ../formula.sh in 
that it will have different phases with some system parameters changing, particularly regarding 
enabling/disabling c-states, changing frequencies, starting/stopping stressors.

The chaos script acts on an environment variable `AVAILABLE_CPUS` that follows the format of: 
`1,2-4,5,6`. This environment variable specifies the list for CPUs available for the script to 
manipulate and pin stress-ng processes to (workers not the orchestrator which should stay pinned 
to the first CPU 0). You should check explicitly that 0 is not in `AVAILABLE_CPUS`.

The 'chaos' part of the chaos script is in that the run would have multiple phases of 30s lengths 
(configurable), the user would just need to input the length of the entire experiment in seconds 
and the script would calculate the how much steps/phases are needed. As I said the 'chaos' part 
comes in that for each phase, what each CPU in the `AVAILABLE_CPUS` does is selected randomly.

In order to ensure the repeatablity of the experiment a SEED is used with python random functionality. 
Repeatability is per host, since the possible states change.

There are a number of state each CPU can be in:
1. A CPU is idle: It has no workload pinned, and C-states are enabled
2. A CPU is not idle: it has a workload pinned, with C-states disabled, and a frequency from those 
available on the host (should be read from the host on startup) that are shown for cpupower frequency-info 
selected.
3. A CPU is not idle: it has a workload pinned, with C-states enabled and a frequency selected 
(on of those available on the host)

So there are 3 axes of variability: workload/no workload; c-states enabled/disabled; frequencies; 
with the frequency not mattering when no workload is pinned, and the case where workload is not 
pinned having one C-states enabled.

So the runner would have a list of CPU states per-run to update and wait for the specified duration.

For the compose file, I want to reuse the same pattern as ../docker-compose-amd.yaml and ../docker-compose-intel.yaml 
with host specific docker files. I however want to write to a local CSV only. And have the 
formula write to CSV as well. The goal is to have the input collection run separately 
from the inference, as I will be testing out different approaches trying to modify SmartWatts. 
The script `chaos.sh` should only have the data collection step, supposing that running 
the formula inference step using CSV is not doable, if it doable then inference should also 
run in parallel and write to CSV.

For the events to use for the core group, I want to use the maximum number of events, without having 
the group be not scheduled to the lack of PMUs taking into account that one General Purpose PMU/MSR 
is used up by NMI Watchdog. You can find more detail in: ../docs/issues.md.

Output for formula should be written to ./chaos/data/formula-output/ for formula and ./chaos/data/sensor-csv/ 
for csv
