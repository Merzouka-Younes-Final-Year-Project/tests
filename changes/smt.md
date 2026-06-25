I want to add another smt script to validate the behavior of scaphandre and if it capture smt 
correctly. The behavior we aim to capture is whether it detects if two cores are virtual cores (HyperThreads) 
running on the same physical thread. The expected behavior is that such cores would have higher 
power than a single virtual core running on a single physical core, but lower than two virtual cores 
running on two physical cores.

Pre and post stressor should be 30s. Settling should be 30s as well

The smt script should follow the following steps:
1. Start with a pre-stressor window where no stressor is running. record (start 1)
2. Disable C-states and start the stressor on the workload core. (record). Wait for settling period.
3. Enable C-states and stop stressor. record (start 2)
4. Wait for pre-stressor period.
5. Disable C-states Start stressor on workload core and the core in ADJACENT_CPU. If you can omit 
the env and get the adjacent CPU to the workload core using the linux file system that would be 
great, if not just rely on it. record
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
