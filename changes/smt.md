I want to add another smt script to validate the behavior of scaphandre and if it capture smt 
correctly. The behavior we aim to capture is whether it detects if two cores are virtual cores (HyperThreads) 
running on the same physical thread. The expected behavior is that such cores would have higher 
power than a single virtual core running on a single physical core, but lower than two virtual cores 
running on two physical cores.

Pre and post stressor should be 30s. Settling should be 30s as well

The smt script should follow the following steps:
1. Start with a pre-stressor window where no stressor is running. record (start 1)
2. Disable C-states and start the stressor on the workload core. record (stressor 1). Wait for settling period.
3. Enable C-states and stop stressor. record (start 2)
4. Wait for pre-stressor period.
5. Disable C-states Start stressor on workload core and the core in ADJACENT_CPU. If you can omit 
the env and get the adjacent CPU to the workload core using the linux file system that would be 
great, if not just rely on it. record (stressor 2)
6. Wait for settling period.
7. Disable C-states and stop stressor. record (start 3)
8. Wait for pre-stressor period.
9. Disable C-states on the WORKLOAD_CPU and another idle cpu that is not adjacent to the workload 
cpu (you can use TARGET_CPU after checking adjacency) and also start the stressor on both. record 
10. Wait for settling
11. Stop stressors and enable c-states on both cpus. record
12. Wait for post-stressor period

Check if ADJACENT_CPU is not defined and flag it before starting if you cannot retrieve it directly. 
Make sure that the ADJACENT_CPU is not the CPU selected for step 9, the CPU that is supposed to be 
on a different physical core from that of WORKLOAD_CPU

I also need another script that would, time slide the various parts (start1, start 2, start 3) so 
that all starts are on 0. The goal is to make comparison easier by having similar timestamps of 
different parts aligned (so fr example stressor 1 is around the same as stressor 2).

I also am interested in the sum of the WORKLOAD_CPU and the ADJACENT_CPU, which is what I want to plot 
as well as WORKLOAD_CPU and TARGET_CPU.

The last two requirements would mean that the script needs to be a bit smart. It needs to first 
aggregate power for WORKLOAD_CPU and ADJACENT_CPU let the sum be swa, and aggregate the power for 
WORKLOAD_CPU and TARGET_CPU let the sum be swt. It then needs to use the timestamps for the various 
starts to select only datapoints from WORKLOAD_CPU (the first part) that are >= start 1 and < start 2.
And select the data points from swa that are >= start 2 and < start 3 and select the data points 
from swt that are >= start 3. It then needs to apply the time sliding logic I talked about earlier 
for both the data points and the timestamps and then it should plot everthing into one resulting 
plot.

All other plots (except for expected) should be kept just like in ../formula.sh for debug purposes 
the above plot should be added along the others and should be part of the curated list of graphs. 
Name it appropriately (maybe experiment_results).

  ┃  Ok I want to work on another script for SMT. you can find the details in @changes/smt.md I want to
  ┃  first confirm that you understand the experiment and that you understand what I want to plot for
  ┃  the experiment results and what data processing I want to do.

