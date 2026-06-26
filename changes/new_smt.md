I want to change the current smt setup. The current setup in ../smt.sh uses and reports core power 
I want it to rather report consumers power.

For the experiment, I want to change it to rather than run different phases run the stressor on all 
the cores (workload, adjacent and separate) fixing the same frequency and disabling c-states. for a 
duration settle of 60s, with 30s pre and 30s post.

I want to report all what is currently reported. But I want one addition. Since all the stressors 
(stress-ng) processes will run at the same time the current extract logic will in ../extract.sh 
would only report the metrics of the first (validate first). But I need all three. This is 
why I want to have a separate `consumers` directory that would have records of {"consumers" : [{...}]} 
for each experiment where records in the array contain the values already present in the current 
consumer but for all stress-ng processes with non-zero consumption.

After we have the consumers data I want to go through the data for each experiment and generate 
two other consumptions swa (which is the sum of the process that ran on the two cores workload and 
adjacent) and sws (the sum of the two processes that ran on workload and separate cores) this means 
that you would need to record and later use the pids of the stressors to differentiate between each, 
is this feasible?

I would then just want to plot an experiment_results plot that shows the sws and swa values throughout 
the experiment.

Make sure the keep the current plumbing of folder structure, curration and support for multiple 
tags.

The reason for this change is that since all 3 processes ran for the same duration a cpu time based 
approach would assign them an equal weight, however an approach that is smt aware would have the 
swa be lower than the sws.
