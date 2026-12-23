#!/bin/sh
# Run as root on the test kernel, with CPUs 0 and 1 available, using a built
# idle-poll-probe. Default to the hardware window; the TCG runner passes 1000.
set -eu
probe=${1:?usage: idle-poll-test.sh /path/to/idle-poll-probe [window_us]}
window=${2:-200}
params=/sys/module/kernel/parameters
trace=/sys/kernel/tracing/instances/idle-poll-$$

[ "$window" -gt 0 ] || { echo 'polling window must be a positive number of microseconds'; exit 1; }
[ "$(cat "$params/idle_poll_us")" = 0 ] || { echo 'idle_poll_us did not start disabled'; exit 1; }
[ "$(cat "$params/idle_poll_cpus")" = 0 ] || { echo 'idle_poll_cpus did not start uncapped'; exit 1; }
mkdir "$trace"
trap 'echo 0 > "$params/idle_poll_us"; echo 0 > "$params/idle_poll_cpus"; rmdir "$trace"' EXIT
trap 'exit 1' HUP INT TERM

# Isolate our trace from the rest of the system, order events from the waker
# and waiter on one clock, and trace only the two CPUs involved.
echo 0 > "$trace/tracing_on"
echo global > "$trace/trace_clock"
echo 3 > "$trace/tracing_cpumask"
echo 512 > "$trace/buffer_size_kb"
echo 'cpu == 1' > "$trace/events/sched/sched_wake_idle_without_ipi/filter"
echo 'prev_pid == 0' > "$trace/events/sched/sched_switch/filter"
echo 'success == 1' > "$trace/events/timer/tick_stop/filter"
for event in power/cpu_idle sched/sched_wake_idle_without_ipi sched/sched_switch timer/tick_stop; do
	echo 1 > "$trace/events/$event/enable"
done

check_idle() {
	echo "$1" > "$params/idle_poll_us"
	echo > "$trace/trace"
	echo 1 > "$trace/tracing_on"
	timeout 10 "$probe"
	echo 0 > "$trace/tracing_on"
	awk -v window="$1" '
		/\[0*1\]/ && /cpu_idle: state=0 / { poll++; after_poll=1 }
		/\[0*1\]/ && /cpu_idle: state=1 / {
			wfi++
			slept=1
			if (after_poll && saw_tick_stop)
				poll_to_tickless_wfi++
		}
		/\[0*1\]/ && /sched_switch:/ { after_poll=slept=saw_tick_stop=0 }
		/\[0*1\]/ && /tick_stop: success=1 / { tick_stop++; saw_tick_stop=1 }
		/idle-poll-probe-/ && /\[0*0\]/ && /sched_wake_idle_without_ipi: cpu=1/ && after_poll && !slept { no_ipi++ }
		END {
			printf "idle_poll_us=%d: polls=%d wfi=%d tick_stops=%d poll_to_tickless_wfi=%d no_ipi_wakes=%d\n", \
				window, poll, wfi, tick_stop, poll_to_tickless_wfi, no_ipi
			if (!wfi || !tick_stop || (window ? !(poll_to_tickless_wfi && no_ipi) : poll))
				exit 1
		}
	' "$trace/trace"
}

check_idle 0
echo 1 > "$params/idle_poll_cpus"
check_idle "$window"
