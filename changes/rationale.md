# DVFS - Energy Diff
The goal of this experiment is to show that the consumption is in fact higher at higher frequencies 
empirically. This is meant to be the basis that is used for highlighting the wrong attribution method 
that the old Scaphandre method uses, and in general any tool that relies on CPU time/CPU utilization 
based attribution.

The steps are ...

Aggregating the measurements for the 2 phases to give energy would give a comparable basis to highlight 
the difference in energy as the frequency changes and to also highlight that relying solely on 
time might lead to inconsistent results, since as we the lower frequency phase would run for longer 
but it would have far less energy consumed then the shorter higher frequency phase.

# DVFS - Validation Experiment
This experiment aims to highlight the failure mode of CPU time based attribution. CPU time attribution 
is blind to frequency changes, meaning that for the previous scenario where a phase with lower 
frequency ran for double the time of a phase with high frequency, if such model for attribution was 
asked to assign power to each phase it would assign the bulk of the power to the lower frequency 
phase since it ran longer.

The issue is that any change in frequency is automatically reflected in the input power to the attribution,
which in our case is core domain/host power. This would mean that a simple setup with a phase of 
a high frequency followed by another of a lower frequency would actually show up in host power 
and thus the CPU time model would be able to detect it not because it is correct, but because 
simply the input it used went up or went down.

But the reason the problem of frequency-blindness is relevant is because in a real situation, and 
because the tool is sampling, it has to assign observed energy change to processes based on CPU time. 
And this is where it fails because all it sees is the aggregate and it cannot track changes in input 
power.

So the scenario would need to:
1. Replicate the behavior of change in frequency, meaning a high phase and low phase (half of first 
in terms in frequency) but longer (double of first in terms of time). 
2. Make the tool somehow blind long enough to re-create the effect of having the distribute power 
based purely on information about execution rather than input.

The first point is simple and is similar to the diff one (add details from ../dvfs.sh)
The second point is handled by setting the sampling interval long enough for both phases to execute.

Now there is one caveat, Linux automatically removes any entries of exited processes, meaning Scaphandre 
will not be able to detect the workload generating processes if we start and stop them between 
to of its measurement intervals. This is why in the experiment we run a pre test period where we 
simply run the two processes on the two cores to have Scaphandre register them. And since we want 
to also continue tracking them throughout the experiment we use SIGSTOP and SIGCONT to control their 
execution.

Each process runs on its own core, both to reduce interference and to simplify tracking.

## Another Approach
- A plausible approach as well is one that is similar to that of SMT which would have both the high 
frequency workload run concurrently with the low frequency one. This would have the RAPL reading report 
a single aggregate power. The CPU time method would assign both an equal weight. A DVFS-aware method 
would assign the higher frequency workload significantly more power. While this setup is significantly 
simpler it would require that your system allows running two cores on different frequencies. For 
the test system used (Intel I3) the CPU package has a single voltage rail and I wasn't able to 
set cores at different frequencies even though the `cpupower` utility reported different settings 
the hardware silently ignored them.
- Also another that would show the tracking of DVFS changes more prominently is to have one process 
on one core that goes down in steps while another core goes up in steps along with its process 
the steps should be equal in terms of size/jump which would keep the overall power reported by RAPL 
constant. The CPU time based model would report equal power due to equal execution time, while a 
DVFS-aware method would track the changes in frequency. This approach however has the same limitation 
of requiring the setting of different frequencies for cores, which is why it wasn't used.

# SMT
An SMT-aware approach is able to distinguish between two processes running in parallel (each on 
a Hyper Thread on the same physical core) and two running in isolation: each on a physically distinct 
core. Running two processes on the same physical core using Hyper Threading saves energy at the 
cost of relatively lower computation power due to resource contention. An SMT-aware attribution 
model should be able to register the lower power compared to distinct execution setup.

Just like DVFS, when two processes run in parallel vs separately the system is able to register them 
and reflect them in the RAPL measurement, meaning that the test scenario needs to aggregate the 
measurement across the two experiments (parallel and separate) in a way that would leave it out 
to the attribution model to assign it to the processes based on their work.

For the setup that we used for testing we aimed to do the aggregation by running three processes on 
three distinct Linx CPUs two of which sit on distinct physical cores and two run in parallel on 
the same physical core using Hyper Threading. This would give the attribution tool a single power 
measurement to dis-aggregate. An SMT-aware tool would assign the two workloads running in parallel 
lower power than that of the separately running process and would have their sum lower than than 
the sum of one of them with the separately running process. The separate process would have higher 
power consumption. A CPU time based method would see that all workloads ran for the same duration 
and split the power equal among them.

For the setup, I used my AMD computer which has 8 CPUs meaning 4 physical cores. The workloads were 
run on CPUs 1 and its adjacent (same physical core) 5 and the separate workload was run on CPU 2. 
For context the system CPUs were 0 and 4 both on their own physical core, meaning no interference with 
any of the test cores.
