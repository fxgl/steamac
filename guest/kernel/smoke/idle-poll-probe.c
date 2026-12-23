/* Exercise CPU 1's idle task with local timers and wakes from CPU 0. */
#define _GNU_SOURCE
#include <err.h>
#include <sched.h>
#include <stdint.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { BURSTS = 12, WAKEUPS = 16 };

static void pin_cpu(int cpu)
{
	cpu_set_t cpus;

	CPU_ZERO(&cpus);
	CPU_SET(cpu, &cpus);
	if (sched_setaffinity(0, sizeof(cpus), &cpus))
		err(1, "pin CPU %d", cpu);
}

static void sleep_us(long us)
{
	struct timespec t = { .tv_nsec = us * 1000 };

	if (nanosleep(&t, NULL))
		err(1, "nanosleep");
}

static int64_t now_ns(void)
{
	struct timespec t;

	if (clock_gettime(CLOCK_MONOTONIC, &t))
		err(1, "clock_gettime");
	return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void send_byte(int fd)
{
	if (write(fd, "x", 1) != 1)
		err(1, "write");
}

static void receive_byte(int fd)
{
	char byte;

	if (read(fd, &byte, 1) != 1)
		errx(1, "wake handshake failed");
}

static void train(void)
{
	for (int i = 0; i < 16; ++i)
		sleep_us(10);
}

int main(void)
{
	int ready[2], wake[2], status;
	pid_t pid;

	if (pipe(ready) || pipe(wake))
		err(1, "pipe");
	pid = fork();
	if (pid < 0)
		err(1, "fork");
	if (!pid) {
		pin_cpu(1);
		close(ready[0]);
		close(wake[1]);
		if (prctl(PR_SET_TIMERSLACK, 1UL, 0UL, 0UL, 0UL))
			err(1, "prctl(PR_SET_TIMERSLACK)");
		for (int burst = 0; burst < BURSTS; ++burst) {
			/* Build short-idle history without depending on cross-vCPU timing. */
			train();
			for (int i = 0; i < WAKEUPS; ++i) {
				send_byte(ready[1]);
				receive_byte(wake[0]);
			}
		}
		for (int i = 0; i < 4; ++i) {
			train();
			/* Outlast the poll and several scheduler ticks, then wake by timer. */
			sleep_us(50000);
		}
		_exit(0);
	}

	pin_cpu(0);
	close(ready[1]);
	close(wake[0]);
	for (int i = 0; i < BURSTS * WAKEUPS; ++i) {
		int64_t deadline;

		receive_byte(ready[0]);
		/* Give the waiter time to block, varying the delay inside each burst. */
		deadline = now_ns() + 25000 * (1 + i % 4);
		while (now_ns() < deadline)
			;
		send_byte(wake[1]);
	}

	if (waitpid(pid, &status, 0) < 0)
		err(1, "waitpid");
	return !WIFEXITED(status) || WEXITSTATUS(status);
}
