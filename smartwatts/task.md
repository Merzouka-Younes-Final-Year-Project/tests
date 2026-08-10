- The infer step is still blocking, I think the best thing to do is to allow the user to Ctrl-C and 
handle that to actual stop and remove the container.
There is also an issue with ./validation/per-core-freq-error.sh
```txt
Done. Extracted data in ./extracted/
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
/home/merzouka/code/projects/pfe/tests/common.sh: line 341: HW_FREQ_MIN_MHZ: unbound variable
```

Below I am talking about all the validation scripts: ./validation/chaos.sh, ./validation/per-core-freq-error.sh, 
./validation/general.sh
- I need to add an 'all' option that would run the full pipeline.
- I need to redefine the pipeline. The collection step is fine. For inference, rather than having 
a single image to run to infer and estimate the data, we would switch to an array of images, 
almost like the original ../ scripts do. The inference step now runs all of the images in 
parallel. All writing to different folders. The folder to write to is the tag name, so for 
the images `vmerv/smartwatts:xgboost`, it would be xgboost. The result calculation would run just 
after inference after all containers are done. No inference should run during metric gathering 
(running hwpc-sensor) in order to avoid purtubing the system. The result calculation would follow the 
same current pattern and would write to a specific folder that specifies the tag, both for the 
extraction step and the curation step.
- For the current implementation rather than relying on an environment variable to specify the 
image for inference, make it an argument that is provided. If nothing is provided then run inference 
on all images in the images array in the script.
- In order to preserve idempotency, when doing inference and calculating results, there is no 
need to archive. If inference and results folders exist then fail and tell the user to delete 
them manually. If specifying all, default to archiving, with a `--no-archive` option removing 
the entire experiment folder after prompting the user for confirmation before proceeding.
- One thing that would be challenging would be leaving out the stopping of inference containers 
to the user. I do not know what the current implementation, but I think that a really simple 
implementation for verifying if inference is done for a given container is to use a hash function 
that would hash the global power estimation and see if the hash changed between two measurements 
of 2 minutes each. If the hash didn't change for 3 runs then the container is powered down. Another 
maybe more robust approach would be inspecting the logs. There is a pattern I think where if the 
inference ended the logs would just have reporting set as non. Watch out though when I tested out 
xgboost it was extremely slow at emitting new records and had many None rows. I suggest you 
try starting a test container and seeing its logs and if there are any patterns. Also spin out an 
agent to check official documentation for any help on the matter.
