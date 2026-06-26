Ok, so the current setup for having workloads scale with frequency dips didn't quite work, even 
when constraining the range of the frequency. This is because the hardware has a limited number of 
steps to set anyways.

I want to change the experiment a bit.
First I want to have a first part to show that a CPU energy consumption at a higher frequency for 
shorter period is higher than energy consumption at a lower frequency for a longer duration.

This is why I intend to have an experiment that runs the first version in the TAGS array and reports 
power. This experiment would start (start) settle for a bit (PRE default 30s), (stressor_1) set the frequency of the system to a high frequency 
for example frequency max & disable c-states and start the stressor. (stopped_1) Stop stressor Enable c-states & wait for a duration (SETTLE default 30s).
(stressor_2) Set frequency to half of the previous frequency, for example max/2 run the disable c-states and 
start the stressor for double the previous (SETTLE * 2). (stopped_2)Then enable c-states and settle (POST = PRE) (end).

I want to save the entire results of the experiment for debugging.

Along with the experiment results for the energy diff. I want to add another plot. The plot would 
calculate the energy not the power. It would extract data for the core domain: in sockets/ for a 
given experiment each record has a field "core_domain" which contains core domain consumption. It 
should extract those records to a new folder core_domain. Now what the script does is it 
calculates energy and sums up the entire energy for a given part (high frequency or lower frequency).
How it calculate energy is by using the diff between two timestamps (t2 - t1) and multiplying it 
by the second "consumption" value thus: (consumption 2) * (t2 - t1). After summing all the values 
of the records for the specific part (for example for high frequency part >= start and  <stopped_1) 
The output would be a single scalar. After getting two scalars for both parts they should be plotted 
using a simple bar plot with clear labeling.

Prefix all env variables with DVFS or use existing env variables

It is either you have this experiment as a separate script named 'dvfs-energy-diff' or use the 
same script with --energy-diff to run only this first experiment. Save its result in 
dvfs/{data,results}/{$SYSTEM}/{$TAG}/energy-diff

The version to use should be hardcoded and not determined by the order in the TAGS array since not 
all versions have the needed fields (use v_test as default).

Then would come the part that tests actual dvfs support (call it validation, so replace energy-diff 
with validation in the path).

The experiment would set the timing for measurement to a high value to show the error. This means 
changing scaphandre's launch command to have -s option after json argument (./scaphandre json -s ...) 
The time should be set to SETTLE * 4. The experiment aims to show the error in CPU time based 
attribution. It would start will all c-states enabled. (start) It would wait for SETTLE * 4 just to get 
a measurement (stressor_1). It would then disable c-states and set a high frequency and start the stresor on WORKLOAD_CPU 
and settle for SETTLE period. It would then enable c-states and stop the stressor (stopped_1) and 
would wait for SETTLE (stressor_2). It would then start stressor on a different core disable c-states 
and set lower frequency (half of previous) and run the stressor for SETTLE * 2 (stopped_2) and then 
settle for SETTLE duration (end).

This should be repeated another time.

For the second experiment I care about the workload (consumer) data and not the core which is what 
I want to change in the current script. The consumer files (*.json) should record both parts.
Now what I want you is to split records of the two parts (>= stressor_1 <stopped_1) and (>=stressor_2 < stopped_2). 
Have them time slid so that they are start at 0: meaning stressor_1 and stressor_2 should be both offset 
0 and the rest of the times subtracted from them respectively depending on the part.

The I want you to plot the results for both on the same graph and have it named experiment_results. 
I also want for I specify --no-aggregation if possible to have all the graphs for the experiments for a given 
part be of the same color. is that possible?

I forgot one important detail
