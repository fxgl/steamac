#pragma once
#include <mach/mach.h>
#include <stddef.h>
#include <stdint.h>

/// Program counters of another thread of this process, innermost first. The thread is suspended
/// while its frame pointers are followed within [stack_low, stack_high); nothing here allocates or
/// takes a lock then. Returns the number of frames, 0 if the thread cannot be read.
size_t steamac_sample_stack(thread_act_t thread, uintptr_t stack_low, uintptr_t stack_high,
                            uintptr_t *frames, size_t capacity);
