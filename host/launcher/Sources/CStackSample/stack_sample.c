#include "CStackSample.h"

// Return addresses on the stack of system frames carry a pointer-authentication signature above
// the 47-bit user address space.
static uintptr_t strip(uintptr_t address) { return address & 0x00007fffffffffffull; }

size_t steamac_sample_stack(thread_act_t thread, uintptr_t stack_low, uintptr_t stack_high,
                            uintptr_t *frames, size_t capacity) {
    if (thread == mach_thread_self() || capacity < 2 || thread_suspend(thread) != KERN_SUCCESS) return 0;
    arm_thread_state64_t state;
    mach_msg_type_number_t words = ARM_THREAD_STATE64_COUNT;
    size_t n = 0;
    if (thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t)&state, &words) == KERN_SUCCESS) {
        frames[n++] = strip(arm_thread_state64_get_pc(state));
        // The leaf may not have saved it yet; a duplicate of the next frame otherwise.
        uintptr_t lr = strip(arm_thread_state64_get_lr(state));
        uintptr_t fp = strip(arm_thread_state64_get_fp(state));
        while (n < capacity && fp >= stack_low && fp <= stack_high - 2 * sizeof(uintptr_t) && fp % sizeof(uintptr_t) == 0) {
            uintptr_t next = strip(((const uintptr_t *)fp)[0]);
            uintptr_t pc = strip(((const uintptr_t *)fp)[1]);
            if (n == 1 && lr && lr != pc) frames[n++] = lr;
            if (!pc || n == capacity) break;
            frames[n++] = pc;
            if (next <= fp) break;
            fp = next;
        }
    }
    thread_resume(thread);
    return n;
}
