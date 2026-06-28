# Goal
I want to show that my approach correctly handles and is immune to perturbation due to co-runners and 
C-state transitions to be more specific of unrelated cores.

# Rationale
If multiple physical cores are running on a low frequency due to low activity, if a single core 
due to the starting of a heavy workload has its frequency rise, thus driving the whole power consumption
of the package significantly up. The other cores should keep a somewhat of a constant power consumption 
profile, since the workload didn't concern them both when the workload started and after it finishes. 
The workloads executing on them, shouldn't get disrupted either.

The introduced worker is pinned to an unrelated core, while for example another process running 
on another core is also running.

A model that is resilient to contention would be able to keep the disruption of co-runners to a 
minimum, a model that is not would have the co-runners attributed power they are not responsible for. 
This is exactly where a CPU time based method would fail because it sees all processes that ran 
for the same duration as having done the same work, which in this scenario would have the 
low frequency worker attributed higher power than that of its own, which then gets suddenly 
removed from its reported power when the other heavier worker finishes.

The reason of focusing on C-states as well when it comes to contention between cores, is that they 
introduce another type of failure mode one where a co-runner benefits from a power gain even 
though its workload didn't change simply because another co-runner became idle.

# Setup

Start all CPUs with c-state disabled,
set the governor of the system to `ondemand`, cap the power for all cores to the minimum frequency (start) except for target and its adjacent.
Start a stressor on the workload cpu. SETTLE for 30s. 
for the target cpu it would keep the full range but adhere to the ondemand governor its idle state would be set to disabled (start_target).
Start a stressor on the target cpu. Settle for 30s (stopped_target). Stop the workload on the target CPU and enable c-states for it. 
Settle for 30s (stopped_workload). Stop second stressor on workload cpu. settle for 30s(end)

The script should validate that C_STATE_WORKLOAD_CPU and C_STATE_TARGET_CPU are on physically different 
cores.

I want to also modify the report_metrics.py to support a --split-column flag which specifies the 
column to use to split the values. If the script also relies on a column before and after than 
also add two flags --before-column and --after-column. I want to use it to also report the metrics 
for this setup with proper column matching (start_target, stopped_target, stopped_workload).

# Implementation details
The script would be largely similar to ../dvfs.sh and ../smt.sh in terms of plumbing, it would 
support PID extraction using the function in ../common.sh, it would support re-plotting on demand, 
it would support tags, it would support curration of results, it would support archiving, noise 
reduction, warming up.

