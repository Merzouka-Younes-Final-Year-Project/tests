There is an error with ./validation/per-core-freq-error.sh
```txt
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
 ✔ Container sw-per-core-sensor-csv Started                                                                                                       5.3s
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
  → phase 1 cgroup scope: docker-e14cf07843c5882616a83d2072bdbdb97a383cc4b4baa109ccf106c3eb36176e.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-d42857baf1cbaeb34d229ed39122e1653c6a63c0df5852ce9d77ae307c4f7b4a.scope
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
  → phase 1 cgroup scope: docker-6083e1985f3b7d8d20beeeed2da20e1453bc52c74d19f56d83b2cc449a1e7d84.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-2d811934c4086dab3b714e44fa34c338d07f4e1b36f497f8439f476f1bb6287e.scope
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
  → phase 1 cgroup scope: docker-859f7b32e9ebb217794fb400747568a21a4733ee82f5c1a4d9fa4d55eb37b4d9.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-fc43581d0d8b85715c9a9accb42e76311c9add2fa10ed98b2f64c80b50ede8fe.scope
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
  → phase 1 cgroup scope: docker-e68e1a250b5b48e84dcb50a6a1c268eccf0c01ae8fb8d02ba2f12a22df1bef04.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-9d60c186ab6297dc21a4f8dbf71f155dbd5974502b0a8111fd708368a7fa3f47.scope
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
  → phase 1 cgroup scope: docker-17f9851b9f28506caf77fe9977cbb5d60c5ac39fd0a2a1351784dafe966f41e1.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-3c678e65f916f7380bd4686ccef03a23769f94f092c24f1581dab5ac43b92475.scope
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
  → phase 1 cgroup scope: docker-a30d11da2c1e6171db0994afd50912b4726ca35ad964334fbc399e1cfab0af8c.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-a008c30d1c7b5df02a3711130355e5786d9b1a2cf62cd47e40772207204045c2.scope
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
  → phase 1 cgroup scope: docker-3c63b3b799d97bd632901f5c3a6c64928bbd490efb99d35953a27073dad2a79c.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-37ac63072487c4b6b1a87d74990150c4be7fb0f61532c981156544e17c9c9353.scope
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
  → phase 1 cgroup scope: docker-fb174900a925c459197b7d81c892a5e663e10a7317c63254fd49806855895c5b.scope
  Waiting for phase 1 stressor to exit...
  [Phase 2] all cores → 3600 MHz, workload core → 2200 MHz (settle 30s, workload 60s)
Setting cpu: 0
Setting cpu: 2
Setting cpu: 3
Setting cpu: 4
Setting cpu: 5
Setting cpu: 6
Setting cpu: 7
  → phase 2 cgroup scope: docker-8f0865b3c676077af38484e6cd446bee474bffdb36e34068f76b53b01ef6fc3f.scope
  Waiting for phase 2 stressor to exit...
  Experiment 8 done.
Stopping SmartWatts stack...
[+] down 1/1
 ✔ Container sw-per-core-sensor-csv Removed                                                                                                       3.9s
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
=== Formula inference (2 image(s), input span ~2247s) ===
  Starting infer container sw-infer-xgboost (vmerv/smartwatts:xgboost)...
adc7929538b520ecf3871b5b268be821c4a7a3ac62f7005bc348acc07295629c
  Starting infer container sw-infer-v1 (vmerv/smartwatts:v1)...
5745416ec7c2967382890c9cf0e3d00528fa502b451788cce6bcbabbf603ee3a
  [xgboost] Waiting for replay (poll 120s, hard timeout 18576s)...
WARNING: [xgboost] no new rapl output for 360s
         (newest 1786441935383 ms < input end 1786443100383 ms). Stopping.
  [v1] Waiting for replay (poll 120s, hard timeout 18576s)...
WARNING: [v1] no new rapl output for 360s
         (newest 1786441908383 ms < input end 1786443100383 ms). Stopping.
  Stopping/removing infer container sw-infer-xgboost...
sw-infer-xgboost
sw-infer-xgboost
  Stopping/removing infer container sw-infer-v1...
sw-infer-v1
sw-infer-v1
=== Results for tag 'xgboost' ===
=== Extracting from inferred PowerReports (/home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/xgboost) ===
=== SmartWatts Data Extraction ===
Found 8 experiment(s)
  Stress: 8 file(s) concatenated
  Host (RAPL): /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/xgboost/sensor-rapl/PowerReport.csv
    → host/1.json  (276 records)
    → host/2.json  (272 records)
    → host/3.json  (271 records)
    → host/4.json  (192 records)
    → host/5.json  (0 records)
    → host/6.json  (0 records)
    → host/7.json  (0 records)
    → host/8.json  (0 records)
    → rapl/1.json  (276 records)
    → rapl/2.json  (272 records)
    → rapl/3.json  (271 records)
    → rapl/4.json  (192 records)
    → rapl/5.json  (0 records)
    → rapl/6.json  (0 records)
    → rapl/7.json  (0 records)
    → rapl/8.json  (0 records)
    → consumer/1.json  (130 records)
    → consumer/2.json  (130 records)
    → consumer/3.json  (130 records)
    → consumer/4.json  (82 records)
    → consumer/5.json  (0 records)
    → consumer/6.json  (0 records)
    → consumer/7.json  (0 records)
    → consumer/8.json  (0 records)
Done. Extracted data in /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/xgboost/extracted/
  Plotting xgboost...
phase1_start (avg): 31.62
phase1_stop (avg): 106.25
phase2_start (avg): 166.25
phase2_stop (avg): 240.88
end (avg): 271.88
Saved plot to /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/xgboost/extracted/consumption_host.png
phase1_start (avg): 31.62
phase1_stop (avg): 106.25
phase2_start (avg): 166.25
phase2_stop (avg): 240.88
end (avg): 271.88
Saved plot to /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/xgboost/extracted/consumption_consumer.png
phase1_start (avg): 31.62
phase1_stop (avg): 106.25
phase2_start (avg): 166.25
phase2_stop (avg): 240.88
end (avg): 271.88
Saved plot to /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/xgboost/extracted/consumption_rapl.png
  Computing per-phase frequency error metrics...
Traceback (most recent call last):
  File "/home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/metrics.py", line 153, in <module>
    main()
    ~~~~^^
  File "/home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/metrics.py", line 101, in main
    m1 = load_power(p1, _ts("phase1_start"), _ts("phase1_stop"))
  File "/home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/metrics.py", line 36, in load_power
    if not os.path.isfile(path):
           ~~~~~~~~~~~~~~^^^^^^
  File "<frozen genericpath>", line 39, in isfile
TypeError: stat: path should be string, bytes, os.PathLike or integer, not NoneType
  → Metrics saved to /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/results/xgboost/metrics
=== Results for tag 'v1' ===
=== Extracting from inferred PowerReports (/home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/v1) ===
=== SmartWatts Data Extraction ===
Found 8 experiment(s)
  Stress: 7 file(s) concatenated
  Host (RAPL): /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/v1/sensor-rapl/PowerReport.csv
    → host/1.json  (276 records)
    → host/2.json  (272 records)
    → host/3.json  (271 records)
    → host/4.json  (165 records)
    → host/5.json  (0 records)
    → host/6.json  (0 records)
    → host/7.json  (0 records)
    → host/8.json  (0 records)
    → rapl/1.json  (276 records)
    → rapl/2.json  (272 records)
    → rapl/3.json  (271 records)
    → rapl/4.json  (165 records)
    → rapl/5.json  (0 records)
    → rapl/6.json  (0 records)
    → rapl/7.json  (0 records)
    → rapl/8.json  (0 records)
    → consumer/1.json  (130 records)
    → consumer/2.json  (130 records)
    → consumer/3.json  (130 records)
    → consumer/4.json  (65 records)
    → consumer/5.json  (0 records)
    → consumer/6.json  (0 records)
    → consumer/7.json  (0 records)
    → consumer/8.json  (0 records)
Done. Extracted data in /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/v1/extracted/
  Plotting v1...
phase1_start (avg): 31.62
phase1_stop (avg): 106.25
phase2_start (avg): 166.25
phase2_stop (avg): 240.88
end (avg): 271.88
Saved plot to /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/v1/extracted/consumption_host.png
phase1_start (avg): 31.62
phase1_stop (avg): 106.25
phase2_start (avg): 166.25
phase2_stop (avg): 240.88
end (avg): 271.88
Saved plot to /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/v1/extracted/consumption_consumer.png
phase1_start (avg): 31.62
phase1_stop (avg): 106.25
phase2_start (avg): 166.25
phase2_stop (avg): 240.88
end (avg): 271.88
Saved plot to /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/data/v1/extracted/consumption_rapl.png
  Computing per-phase frequency error metrics...
Traceback (most recent call last):
  File "/home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/metrics.py", line 153, in <module>
    main()
    ~~~~^^
  File "/home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/metrics.py", line 102, in main
    m2 = load_power(p2, _ts("phase2_start"), _ts("phase2_stop"))
  File "/home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/metrics.py", line 36, in load_power
    if not os.path.isfile(path):
           ~~~~~~~~~~~~~~^^^^^^
  File "<frozen genericpath>", line 39, in isfile
TypeError: stat: path should be string, bytes, os.PathLike or integer, not NoneType
  → Metrics saved to /home/merzouka/code/projects/pfe/tests/smartwatts/validation/per-core-freq-error/experiment/amd/results/v1/metrics
root@fedora:/home/merzouka/code/projects/pfe/tests/smartwatts/validation#
```

Also for the inference step, if a container already exists then you should stop and delete it and start 
the inference container.

./validation/general.sh  failed to produce any records
