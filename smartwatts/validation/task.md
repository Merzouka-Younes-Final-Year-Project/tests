A- I want to do some changes to the current validation flow, for all ./general.sh, ./stable-mean-diff-freq.sh, ./chaos.sh:
1. I want to use a similar setup to ./chaos.sh where the folder chaos doesn't only store results 
but also relevant configuration, documentation, ... Basically anything having to do with the 
experiment, with data and results saved into an experiments folder and the archiving feature 
archiving there to. Note: I am not sure if ./chaos.sh implements this but if not, then we should 
change it to do so.
2. All scripts should have a top level constant/variable that specifies the images to use for 
inference. The main loop of the scripts is only for gather metrics, this would allow doing later 
inference on data that is not necessarily from the current host. This is why we should add a 
separate `infer` command to the scripts that would run the formula on a target folder (`--input`) that 
we specify the path to using the image specified in the variable that I talked about earlier, and 
if possible without added complexity write to a specified folder (`--output`) defaulting to 
formula-output. An idea to simplify this is to basically just mv the specified folder so it matches 
the expectations of smartwatts as per the configuration, you should explore this.
A separate `result` command would run whatever the test tries to test on the inferred 
data taking as input the `--output-dir` argument that defaults to `formula-output`
3. If any of the scripts have their specific environment variable, then it should follow the 
convention of SMARTWATTS_VALIDATION_... like chaos and be defined in the top level .env file

B- I also need to fix the current ./stable-mean-diff-freq.sh or at least look into it. The goal of 
that script is wrong.

The goal is to show that SmartWatts can be inaccurate due to selecting an improper model since 
it uses average frequency per all cores rather than the frequency per core.

The implementation should be that. In the first phase we have the entire system (all cores) set to 
the lowest system frequency in the frequency options that cpupower frequency-info list. 
Then a workload should be started on the WORKLOAD_CPU and run for the SETTLE period, which 
defaults to 60s. We then should move all the cores to the highest possible system frequency 
as per cpupower frequency-info except the workload core which just to make the system select 
an appropriate model. We then would launch a workload on the WORKLOAD_CPU and measure results. 
The error that we are trying to measure (which should be in the final metric) is how much 
did the measurement change between the first phase (all min) and the second phase (all max except 
workload min). We should report both relative error between means (calculate mean of phase 1 
and mean of phase 2 and compare) and the relative error percentage (the previous error as a 
percentage of the mean of the first phase). I am open to other metrics if they are more 
tolerable to noise, but still need a percentage metric to have context into how big the error is actually. 
The metrics script should also report the means of phase 1 and 2 in the per row measurement.

There should be a pre and post wait time for each step which defaults to 30s

Make sure you validate what the current ./stable-mean-diff-freq.sh does before starting the 
planning of the experiment implementation, we should also probably change it into a more appropriate name.

Task: I need two agents, one looking into A and one looking into B, I just need the plan we would 
then work on each step sequentially
