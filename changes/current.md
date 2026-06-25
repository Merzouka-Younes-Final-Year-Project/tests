The current test files lack a few changes to the approach they follow for reducing system noise and restoring it:
1. Disabling swap using swapoff -a and swapon
2. Using userspace governer. This works fine on the AMD machine. But Intel might use intel_pstate 
instead of the acpi-cpufreq driver. You should check for this first. In the case where the driver 
doesn't support userpace governer flag it to the user and tell him to add 'intel_pstate=disable' to 
the grub file and to run grub-mkconfig just like in the current setup for isolcpus/nohz_full. He should 
add it to GRUB_CMDLINE_LINUX example: GRUB_CMDLINE_LINUX="... isolcpus=1-3,5-7 nohz_full=1-3,5-7 rcu_nocbs=1-3,5-7 intel_pstate=disable" (correct me if I am wrong)

These changes would affect: formula.sh, compare.sh, test.sh. This is what I remembered, validate before proceeding.
Plan out the changes first.
