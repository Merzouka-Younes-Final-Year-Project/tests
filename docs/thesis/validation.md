The experiment was inspired by the METRION framework, however we have made some modifications to 
the original method to make it more predictable, more robust, and to ensure repeatability.

Rather than just setting the governor to ondemand, we chose to further reduce the noise and 
variability of the system be fixing the performance of all other cores which the stressor is not 
running in. This is done by setting the governor to userspace and setting the frequency to the 
minimum system frequency. We also enabled c-states to allow idle cores to enter deeper sleep states. 
The core on which the workload runs, is set to ondemand with the full frequency range of the system. 
We kept turboboost enabled to also validate if our model captures it as per the METRION's methodology.

During execution of our experiments we found out that due, to the high overhead of our tool the 
measurements varied widely impacting the performance of our estimation, this can be seen in the plot 
below that plots both the reference power (power - idle power recorded during the first phase) and 
the attributed power. Meanwhile the graph for the reference power is more stable for the experiments 
conducted with the old Scaphandre version.

our version
[contribution_validation_new_overhead.png]

Scaphandre's
[contribution_validation_old_overhead.png]

We attribute this to the variability caused the scheduler when executing our power meter due to 
the fact that it was executing along with other processes on the core reserved for system processes.
This has lead us to pin our power meter to an observer core, in order to reduce variance. We chose 
not to apply the pinning universally since it also impacted the results of the old scaphandre version.

After experiments we noticed that our model overshot when it came to power attribution compared to 
the old Scaphandre which undershot. MAPE naturally penalizes overshooting more than undershooting.
We argue that a proper metric wouldn't care about overshooting 
or undershooting as in our case it is more important to be closer to the target rather than 
were you are coming from (bottom or up). Which is why we chose to also include WAPE {insert equation} as a metric for comparison.

# Results
Our model was able to track the power trends of the workload achieving a MAPE {insert metric}, and 
a WAPE of {insert metric}, which is better than old Scaphandre's results even with favourable 
settings {insert mape and wape}, and also better than metrion's reported error of 4.20% MAPE.

our version
[contribution_validation_new_attributed_vs_measured.png]

Scaphandre's
[contribution_validation_old_attributed_vs_measured.png]

For reference, we also measured the error for old Scaphandre in a setting similar to ours (pinning 
power meter), and it had an error of {insert error in [high]}. This shows that Scaphandre's attribution 
was correct merely because the stressor CPU time was incontended, while adding another contender 
has highlighted the error Scaphandre can show due to frequency blindness. Our error with the observer 
unpinned was {insert error in [high], focus more on wape stating that mape naturally penalizes 
our solution more, due to overshooting you can mention the previous figures for 
overhead as they show clearly that our models sits above the measured reference power while 
scaphandre's below it} which is still lower even with the variability of the target 
which shows the improvement of our model in terms of robustness.
