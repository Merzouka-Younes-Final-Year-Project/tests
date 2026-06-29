# Overview
When it comes to power attribution, one of the most difficult tasks yet important tasks to do is 
to define proper validation scenarios that show the solution works, and is able to deliver on what 
it claims. This is why we defined our own validation framework, to show our solution holds and is 
able to correctly detect the various CPU hardware mechanisms and attributes we set out to address.

# Test environment
## Hardware setup
{EXPLAIN HARDWARE SETUP FROM ./approach.md}

## Noise reduction
Due to the limitations in hardware resources and in order to ensure a proper predictable testing 
environment some system parameters have been tuned to reduce the noise of the system.
{EXPLAIN NOISE REDUCTION TECHNIQUES IN ../approach.md and mainly focus on scripts (../common.sh, ../smt.sh, ../formula.sh, ...) 
THIS SHOULD BE SOMEWHAT OF A HIGH LEVEL WITH JUST NAMES OF THINGS SUCH AS irq, ... ONLY BEING 
MENTIONED, NO NEED FOR SPECIFIC COMMANDS}

# Experiments
## DVFS
{USE THE DOCUMENTATION IN ./dvfs.md FOR THIS SECTION}
### Experiment
{EXPLAIN LOGIC BEHIND EXPERIMENT AND THE STEPS OF IT, WITH TIMING BEING AT THE END AFTER FINISHING 
EXPLANATION}
### Results
{DISCUSS EXPECTED RESULTS, THEY MATCH THE ACTUAL RESULTS}


## SMT
{USE THE DOCUMENTATION IN ./smt.md FOR THIS SECTION}
### Experiment
{EXPLAIN LOGIC BEHIND EXPERIMENT AND THE STEPS OF IT, WITH TIMING BEING AT THE END AFTER FINISHING 
EXPLANATION}
### Results
{DISCUSS EXPECTED RESULTS, THEY MATCH THE ACTUAL RESULTS}
