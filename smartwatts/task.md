Ok great.
There are a couple of issues though:
1. The ./validation/per-core-freq-error.sh has multiple images specified, yet only one (xgboost) 
executed. The scripts should prioritize the arrays defined in the script, you can remove the 
env definitions
2. I specified all as input to the script yet the result step didn't execute:
```txt
Welcome to fish, the friendly interactive shell
Type help for instructions on how to use fish
merzouka@fedora ~/c/p/p/t/smartwatts (main)> cd validation/
merzouka@fedora ~/c/p/p/t/s/validation (main)> sudo su
[sudo] password for merzouka:
root@fedora:/home/merzouka/code/projects/pfe/tests/smartwatts/validation# ./per-core-freq-error.sh all 8
  Available frequencies: 2200 2800 3600 MHz
Preparing experiment dirs...
Archiving existing data and results...
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  SmartWatts per-core frequency error — 8 experiment(s)
  Estimated total time: ~37 minutes (~0h)
  System: amd  |  Workload CPU: 1
  Frequencies (cpupower): 2200 2800 3600 MHz  |  min=2200 max=3600
  Timings: SETTLE=60s  PRE_WAIT=30s  POST_WAIT=30s  WARMUP=300s
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
=== Reducing system noise ===
  Disabling turbo boost (scaling driver: acpi-cpufreq)
    Turbo boost disabled.
Updated device 'enp8s0-2::lan':
Device 'enp8s0-2::lan' of class 'leds':
	Current brightness: 26 (10%)
	Max brightness: 255

  Locking CPU 1 to 2800 MHz
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
System tuned. Settling 10s...
  Disabling C-states on all online cores...
Idlestate 0 disabled on CPU 0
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
Idlestate 0 enabled on CPU 2
Idlestate 1 enabled on CPU 2
Idlestate 2 enabled on CPU 2
Idlestate 0 enabled on CPU 3
Idlestate 1 enabled on CPU 3
Idlestate 2 enabled on CPU 3
Idlestate 0 enabled on CPU 6
Idlestate 1 enabled on CPU 6
Idlestate 2 enabled on CPU 6
Idlestate 0 enabled on CPU 7
Idlestate 1 enabled on CPU 7
Idlestate 2 enabled on CPU 7
Warmup complete.
Starting SmartWatts sensor stack (/home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/docker-compose-amd.yaml)...
[+] up 1/1
 ✔ Container sw-per-core-sensor-csv Started                                                                                                       5.9s
Waiting for SmartWatts to initialize (20s)...
Waiting for sensor CSV output (rapl.csv)...
ERROR: sensor did not produce rapl.csv within 60s. Aborting.
=== Experiment 1 ===
  WORKLOAD_CPU=1  Freq range: 2200–3600 MHz
  [Phase 1] all cores → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 1 cgroup scope: docker-8a311dab68a50aa8f7acb6a27ae3b385767cca7715cbb70f2486849efd5c0e3f.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-45d7cf8bf4e55c5a96b9cb8c9110b4e7cf1536e315c2cb4d0a69ddb31456cd5d.scope
  Waiting for phase 2 stressor to exit...
  Experiment 1 done.
=== Experiment 2 ===
  WORKLOAD_CPU=1  Freq range: 2200–3600 MHz
  [Phase 1] all cores → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 1 cgroup scope: docker-93dde67542d75215b418c64e530961a6aab41360e6459bf6b442f5ecd0bd75af.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-c2d8de8b8e66f41a41c08aa3b7f7b9dc461ab10ecb91a2f49d29f44399b4d4bb.scope
  Waiting for phase 2 stressor to exit...
  Experiment 2 done.
=== Experiment 3 ===
  WORKLOAD_CPU=1  Freq range: 2200–3600 MHz
  [Phase 1] all cores → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 1 cgroup scope: docker-93de88d258395bf34fa51eefd3fb702a64423e530a1952d14f40cae9f7b3ecfd.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-509cc00f00c884a9f5dd81004f970a25087ad91ca194f84165a3a23f8602fe56.scope
  Waiting for phase 2 stressor to exit...
  Experiment 3 done.
=== Experiment 4 ===
  WORKLOAD_CPU=1  Freq range: 2200–3600 MHz
  [Phase 1] all cores → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 1 cgroup scope: docker-8626ddc360bc9ff8a25ba2eec90b919bc5b76974232f93d3be89217522c21ce0.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-c28150aa6a9e0b7ffa03734ce5b7bae22142e12c06d6e99a0f3078d2c1ac79bb.scope
  Waiting for phase 2 stressor to exit...
  Experiment 4 done.
=== Experiment 5 ===
  WORKLOAD_CPU=1  Freq range: 2200–3600 MHz
  [Phase 1] all cores → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 1 cgroup scope: docker-1b2fdc671f423e7ced546c75dcacc07e4c00cc194f7c0f7a8aeb7ab3a9accdb2.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-838284b7fff38f76ede7c1394185e8d2e0c85f24b7346e7ee79a6bf034fad41d.scope
  Waiting for phase 2 stressor to exit...
  Experiment 5 done.
=== Experiment 6 ===
  WORKLOAD_CPU=1  Freq range: 2200–3600 MHz
  [Phase 1] all cores → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 1 cgroup scope: docker-52400ff1d5c86488366c34f6d1e7b2b1d3e98a65a673d6e4adbf8c72ea75e0d6.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-62ddccfe8f56fc764914d797a09d5372df22f67cf5b1f897dca0c9c538cf262c.scope
  Waiting for phase 2 stressor to exit...
  Experiment 6 done.
=== Experiment 7 ===
  WORKLOAD_CPU=1  Freq range: 2200–3600 MHz
  [Phase 1] all cores → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 1 cgroup scope: docker-c3a748fa621aa0ec81b65eae48274b61c9148684b35496059483fc9d739602eb.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-2610620b1b147bc6ebcb9a85e05cd095f1007bba46964e0f99ed84eee960746a.scope
  Waiting for phase 2 stressor to exit...
  Experiment 7 done.
=== Experiment 8 ===
  WORKLOAD_CPU=1  Freq range: 2200–3600 MHz
  [Phase 1] all cores → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 1 cgroup scope: docker-a0f5edb7017445395e25d423bb93753ddab06013c13e3ba4aa4efc9e49552ef4.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-d8d846c2b3ba206c8cce18d9633e0ba20488ae8a8581e408dab1e6caac617e03.scope
  Waiting for phase 2 stressor to exit...
  Experiment 8 done.
Stopping SmartWatts stack...
[+] down 1/1
 ✔ Container sw-per-core-sensor-csv Removed                                                                                                       4.1s
=== Restoring system ===
  Re-enabling turbo boost (scaling driver: acpi-cpufreq)
Idlestate 0 enabled on CPU 0
Idlestate 1 enabled on CPU 0
Idlestate 2 enabled on CPU 0
Idlestate 0 enabled on CPU 1
Idlestate 1 enabled on CPU 1
Idlestate 2 enabled on CPU 1
Idlestate 0 enabled on CPU 4
Idlestate 1 enabled on CPU 4
Idlestate 2 enabled on CPU 4
Idlestate 0 enabled on CPU 5
Idlestate 1 enabled on CPU 5
Idlestate 2 enabled on CPU 5
  Restoring CPU frequency limits: 2200 MHz – 3905 MHz
Setting cpu: 0
Setting cpu: 1
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
Restored. Consider rebooting for full cleanliness.

Done. Sensor CSVs in /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/sensor-csv
Run offline inference + metrics:  ./per-core-freq-error.sh all [images...]  or  ./per-core-freq-error.sh infer [images...]
=== Formula inference (1 image(s), input span ~2239s) ===
  Starting infer container sw-infer-xgboost (vmerv/smartwatts:xgboost)...
ddc7298245fee6bd7a5f81370787900f70aec26de3eb33a3c6708e98f54b8a67
  [xgboost] Waiting for replay (poll 120s, hard timeout 18512s)...
WARNING: [xgboost] no new rapl output for 360s
         (newest 1786389230393 ms < input end 1786390401393 ms). Stopping.
  Stopping/removing infer container sw-infer-xgboost...
sw-infer-xgboost
sw-infer-xgboost
root@fedora:/home/merzouka/code/projects/pfe/tests/smartwatts/validation#
```

There is one thing I want to also consider. In newer smartwatts versions (I am working on improving 
it and thus need to make some changes) the sensor separates idle and dynamic power, and 
uses dynamic power for inference. In the current execution of inference in ./validation/per-core-freq-error/experiment/ 
you can find an example of the current reporting. Idle is reported in sensor-idle. This means 
that for all error calculation scripts that compare sensor-global entries to sensor-rapl 
they should account for the possibility of having idle, in which case per record summation of 
sensor-global + sensor-idle needs to happen and then the comparison to sensor-rapl happens. 
You should also keep the current behaviour as for example v1 (in ./validation/per-core-freq-error.sh) 
does report in the old format

For all of the above, look into the other scripts in case the same wrong patterns repeat.
