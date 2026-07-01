# Note
AI: Do not use the name `stressor` use workload instead. For plots/images keep references 
to them so that the integrator AI can know where to find them, just remove the thesis prefix, 
so for example ./thesis/contention/v_test/contribution_contention_corunner_core_power.png would 
become ./contention/v_test/contribution_contention_corunner_core_power.png
# Overview
To validate my approach I proposed a validation framework that tests each of the behaviors we 
set out to address: DVFS, SMT, contention, C-states, along with a measurement of overhead and a final validation 
approach for general correctness and error rate. The overhead and validation measurements are 
inspired by the METRION framework. The proposition of a new validation framework for DVFS, SMT 
contention and C-states was due to lack of one in the reviewed literature for works that propose 
solutions to the power attribution problem. The only work that proposes such framework is that 
proposed by Bellal et al. in the Investigating Kepler paper, which saved as inspiration for our 
framework. However we weren't able to replicate the full test scenarios due to hardware limitations 
in our setup.

Below is a summary table of validation across the literature. More details are found in ./thesis/validation_report.pdf. 
For SMT while METRION and DEEP-Mon did measure a constant for SMT emperically they didn't validate 
if their approach handled it correctly.'

| Paper | Ground Truth | Main Metric | Overhead Unit | SMT | DVFS | C-states | Contention |
|-------|-------------|-------------|--------------|-----|------|----------|-----------|
| DEEP-mon | RAPL | % exec time / % power | % | Tested | No | No | Partial |
| EnergAt | RAPL | 4.52% error margin | % energy | No | No | No | Tested |
| METRION | RAPL | 4.2% MAPE (CPU) | % runtime | Tested | Tested | No | No |
| SelfWatts | RAPL | ~2 W error | Watts | No | Tested | Claimed | No |
| SmartWatts | RAPL | PKG: 3.3 W, DRAM: 0.6 W | Watts | Enabled | Tested | Enabled | No |
| WattsKit | PowerSpy | 1.35% error (1.60 W) | Not reported | No | No | No | Partial |

Only METRION tested both SMT and DVFS with dedicated methodology. No paper tested all four features under controlled conditions.

# Experimental Setup
## Hardware Environment
{YOU SHOULD ADD THE HARDWARE SETUP AND PRESENT IT APPROPRIATELY, DETAILS CAN BE FOUND IN ./approach.md}

## Noise Reduction
Due to hardware limitations we needed to reduce the noise in the system and make the system more 
predictable in order to ensure the reliability of our results. Below are some general system optimizations, 
we also applied some optimizations specific to some experiment which we will detail in their 
appropriate sections.
{ADD DETAILS ABOUT NOISE REDUCTION FROM ./noise.md and ./approach.md}

## Improving Results
In order to improve our results we also employed recommendations for experiment conduction as well 
as data handling, following the recommendations of [Green Software Engineering Done Right: a Scientific Guide to Set Up Energy Efficiency Experiments](https://luiscruz.github.io/2021/10/10/scientific-guide.html). 
{FETCH THE PAGE OR TELL ME TO PROVIDE IT, AND LOOK WHICH ARE USED IN THE SCRIPTS: 
.../dvfs.sh, ../contention.sh, ../overhead.sh, ../validation.sh, ../smt.sh and in the python 
scripts folder ../scripts/
}
For the workload we used a CPU bound workload by the `stress-ng` suite similar to what Bellal et 
al. used, the workload was pinned to a specific core and was ensured to have the least amount 
of contention possible. Which core it was pinned onto depends on the experiment and the system.

# Experiments
{THIS SECTION WOULD CONTAIN THE EXPERIMENTS CONDUCTED, THE NOVEL ONES (DVFS, SMT, CONTENTION+C-states) SHOULD BE DETAILED WITH 
RATIONAL, SETUP, AND EXPECTATIONS FOLLOWING THE BELLAL et al. PAPER. 
ALL EXPERIMENTS WOULD HAVE A RESULTS SUB SECTIONS USE FULL NAMES FOR EXPERIMENTS (eg. DVFS -> 
Dynamic Voltage and Frequency Scaling)
IF I FORGET TO MENTION WHICH SCRIPTS HAVE EXTRA NOISE REDUCTION TECHNIQUES THEN MENTION IT
MAKE SURE TO MENTION THE SYSTEM THAT WAS TO RUN THE EXPERIMENTS AND GET THE RESULTS IF APPROPRIATE
IF POSSIBLE LOOK AT GRAPHS AND ADD APPROPRIATE FIGURE TITLES
}

## DVFS
{YOU CAN YOU THE DOCUMENTATION IN ./dvfs.md and the script in ../dvfs.sh AS REFERENCES}
{THE INTEL SYSTEM WAS USED TO RUN THIS}
### Experiment
As you can see in the bar plot below, the power consumed by the system in high frequency is much 
greater than that for low frequency. The bar plot below is the energy consumed by the system when 
running at maximum frequency vs that consumed when running at half the frequency for double 
the duration. This goes to show that considering frequency is very important for accurate power 
attribution.
{
YOU CAN VIEW THE ENERGY-DIFF EXPERIMENT OF DVFS FOR DETAILS ABOUT THE EXPERIMENT, MAKE SURE 
MY DESCRIPTION IS CORRECT.
THE PLOT IS IN
./thesis/dvfs/v_test/contribution_high_vs_low_energy_diff.png
}
### Expectation
### Results
As shown in the graphs the original version of Scaphandre incorrectly attributes more power to 
the low frequency workload than the high power workload, while our approach is able to correctly 
attribute it.
{OLD SCAPHANDRE GRAPH IN ./thesis/dvfs/v1/contribution_old_dvfs_results.png}
{NEW SCAPHANDRE GRAPH IN ./thesis/dvfs/v_test/contribution_new_dvfs_results.png}

## SMT
{YOU CAN YOU THE DOCUMENTATION IN ./smt.md and the script in ../smt.sh AS REFERENCES}
{THE AMD SYSTEM WAS USED TO RUN THIS}
### Experiment
### Expectation
### Results
The old version of Scaphandre attributes the same power to all workloads and thus their sum is 
equal as shown in the figure below.
{OLD SCAPHANDRE GRAPH IN ./thesis/smt/v1/contribution_old_smt_results.png}
Our approach correctly identifies that the parallel workloads consume less power, and the 
separate workloads more, and is able to show that the sum of parallel workloads (~ total physical 
core power due to isolation) is lower than the sum of the separate workloads, thus reflecting 
the power/energy saving of parallel execution.
{NEW SCAPHANDRE GRAPH IN ./thesis/smt/v_test/contribution_new_smt_results.png}

## Contention and C-states
{YOU CAN YOU THE DOCUMENTATION IN ./contention.md and the script in ../contention.sh AS REFERENCES}
{ADD DOCUMENTATION OF EXTRA NOISE REDUCTION TECHNIQUES TO AVOID THE CORE WAKING UP}
{THE AMD SYSTEM WAS USED TO RUN THIS}
### Experiment
### Expectation
### Results
The graph below shows the power consumption of the core used to run the noisy co-runner and 
we can clearly see that the core had very little activity when the runner was not on the 
core (i.e. before and after starting the runner).
{YOU CAN FIND THE GRAPH IN ./thesis/contention/v_test/contribution_contention_corunner_core_power.png
}
{FOR METRICS USE AVERAGE MAPE}
after running the experiments the old version of Scaphandre showed that it was affected by co-runner 
contention with an energy gain of {INSERT MAPE in ./thesis/contention/v1/start_error
} when the workloads started a jump of {INSERT DIFF 
MICROWATTS from same file}. It then dipped significantly as the core activity lowered with an 
energy difference of {INSERT MAPE in ./thesis/contention/v1/stop_error
} and a jump of {INSERT MICROWATTS FROM SAME FILE}
{SHOW GRAPH OF POWER IN ./thesis/contention/v1/contribution_contetion_old_experiment_results.png
}

{ADD SIMILAR ANALYSIS FOR NEW APPROACH USING THE FILES BELOW
./thesis/contention/v_test/start_error
./thesis/contention/v_test/stop_error
./thesis/contention/v_test/contribution_contetion_new_experiment_results.png
}

## Overhead
The overhead test is the same one proposed by METRION.
{YOU CAN FIND MORE DETAILS IN ./overhead.md AND THE SCRIPT IN ../overhead.sh, YOU SHOULD MENTION 
THE EXTRA NOISE REDUCTION SETUP THAT IT HAS}
{THE INTEL SYSTEM WAS USED TO RUN THIS}
### Results
After conducting the test our approach showed more overhead than the previous method, which probably 
attributed to the communication between userpace and kernelspace through Ring Buffers and the 
high execution volume of sched_switch. The old Scaphandre version had an overhead of {
USE THE AVERAGE RELATIVE VALUE OF THE METRICS FILE BUT MULTIPLY IT BY 100 TO GET PERCENTAGE 
./thesis/overhead/v1/metrics
}. While our approach had an overhead of {
USE THE FILE BELOW APPLYING THE SAME TRANSFORMATION
./thesis/overhead/v_test/metrics
}
{
INCLUDE BOTH POWER CHANGE GRAPHS IN
./thesis/overhead/v1/contribution_overhead_old_rapl_consumption.png
./thesis/overhead/v_test/contribution_overhead_new_rapl_consumption.png
}

## Validation
The validation test was the same as proposed by METRION.
{YOU CAN FIND MORE DETAILS IN ./validation.md AND THE SCRIPT IN ../validation.sh, MAKE SURE TO 
MENTION ANY EXTRA NOISE REDUCTION SETUP}
{THE AMD SYSTEM WAS USED TO RUN THIS}
### Results
Our method improved the error significantly from CPU time based attribution that the old 
Scaphandre has. Our approach recorded an error of {
INSERT AVERAGE MAPE ERROR FROM
./thesis/validation/v_test/metrics
}. While old Scaphandre had an error of {
INSERT AVERAGE MAPE ERROR FROM
./thesis/validation/v1/metrics
}
{
INSERT GRAPHS FOR ATTRIBUTED POWER VS CALCULATED ADDED ACTIVE POWER OF THE WORKLOAD
./thesis/validation/v1/contribution_validation_old_attributed_vs_measured.png
./thesis/validation/v_test/contribution_validation_new_attributed_vs_measured.png
}

# Synthesis
Beside the overhead and the validation experiments, our proposed framework was successfully used 
to validate that our approach correctly models the desired behavior. However the proposed 
validation framework is still lacking in terms of describing how much correct a given approach is 
as it doesn't provide a measure of that.

# Future Perspective
- We aim to improve our current model to be more resilient to contention effects.
- The current validation approach is able to correctly validate whether a given approach handles 
SMT, DVFS, and contention. We aim to enhance it to also measure how much correct it is.
- Improve the overhead of the tool
