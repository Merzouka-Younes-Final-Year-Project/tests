- I want to change the ./validation/chaos.sh script to also calculation the general error, between 
the general folder (the estimation of host level power) and the actual rapl measurement. There 
is also an issue with the validation phases. In the current data there are supposed to be 30 but only 
4 where extracted. There is also an issue with that there is no way for the inference to end on 
its own or gracefully, smartwatts keeps waiting for inputs and looping indifinitely. Can you look into 
it? May be it is just that I haven't hit the actual point it stops. There is an issue with the image to use 
for inference, even though I changed to top level .env it is still not being set in the ./validation/chaos.sh 
infer step
- The ./validation/general.sh is not executing at all and it is stuck on PID retrieval. I think 
we should skip that step if it snot necessary, do not change anything just validate if it is needed 
or not
- There is an issue with ./validation/per-core-freq-error.sh "
Idlestate 1 disabled on CPU 0
Idlestate 2 disabled on CPU 0
Idlestate 0 disabled on CPU 1
Idlestate 1 disabled on CPU 1
Idlestate 2 disabled on CPU 1
Idlestate 0 disabled on CPU 2
Idlestate 1 disabled on CPU 2
Idlestate 2 disabled on CPU 2
Idlestate 0 disabled on CPU 3
Idlestate 1 disabled on CPU 3
Idlestate 2 disabled on CPU 3
Idlestate 0 disabled on CPU 4
Idlestate 1 disabled on CPU 4
Idlestate 2 disabled on CPU 4
Idlestate 0 disabled on CPU 5
Idlestate 1 disabled on CPU 5
Idlestate 2 disabled on CPU 5
Idlestate 0 disabled on CPU 6
Idlestate 1 disabled on CPU 6
Idlestate 2 disabled on CPU 6
Idlestate 0 disabled on CPU 7
Idlestate 1 disabled on CPU 7
Idlestate 2 disabled on CPU 7
=== Warmup (300s, results discarded) ===
taskset: failed to execute ./stress-ng: No such file or directory
"
