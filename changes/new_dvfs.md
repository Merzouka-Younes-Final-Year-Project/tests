I want to change the way the DVFS experiment works. My current approach is explained in ./dvfs.md. 
The main issue with that approach is the fact that the hardware doesn't allow setting different 
frequencies for cores, it simply picks the highest.

So instead of having two cores one that goes up and another that goes down in frequency. I would 
have the whole package go down in three steps. At each step I would lower the package frequency and 
start a stressor in one of the cores in the set WI = {WORKLOAD_CPU} U {IDLE_CPUS}. So first 
step frequency is high I start a stressor in WORKLOAD_CPU for example, in step 2 frequency is 
lower I start another stressor in IDLE_CPU1, in step 3 frequency is lower I start another stressor 
in IDLE_CPU2. The goal is the counteract the energy saving of reduced frequency with a higher 
workload. If possible try to make it more dynamic by detecting the size of the WI set and 
changing the number of steps and size of the step depending on that. Also make sure to make it 
dynamic by not fixing a fixed size for the step and dynamically reading min and max.

The command for setting the frequency for the entire package uses cpupower and an example can be 
found in ../common.sh.
