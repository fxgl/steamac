// Keeps the VM process alive when macOS returns the importance of a Mach message twice
// (STEAMAC-CX/D2, issue #212: "Voucher importance count underflow", often on a screenshot).
//
// AppKit takes an importance boost with messages from the frontmost app and gives it back when the
// message is handled. When one is given back too often, the kernel answers KERN_FAILURE and
// libdispatch aborts the process on purpose; for KERN_INVALID_TASK it carries on. Nothing is owed
// to the kernel in either case, so report the second. What returns the boost twice is not known.
//
// dyld applies __interpose only from libraries linked at launch: hence a dylib of its own.
#include <mach/mach.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

extern kern_return_t mach_voucher_attr_command(mach_port_t, mach_voucher_attr_key_t, mach_voucher_attr_command_t,
                                               uint8_t *, mach_msg_type_number_t, uint8_t *, mach_msg_type_number_t *);

static atomic_uint calls;
static atomic_flag reported = ATOMIC_FLAG_INIT;

/// Calls that came through the guard: --selftest-settings checks that dyld applied it.
__attribute__((visibility("default"))) unsigned steamac_voucher_guard_calls(void) { return atomic_load(&calls); }

static kern_return_t guarded_command(mach_port_t voucher, mach_voucher_attr_key_t key, mach_voucher_attr_command_t command,
                                     uint8_t *in, mach_msg_type_number_t in_size, uint8_t *out,
                                     mach_msg_type_number_t *out_size) {
    kern_return_t result = mach_voucher_attr_command(voucher, key, command, in, in_size, out, out_size);
    atomic_fetch_add_explicit(&calls, 1, memory_order_relaxed);
    if (result != KERN_FAILURE || key != MACH_VOUCHER_ATTR_KEY_IMPORTANCE ||
        command != MACH_VOUCHER_IMPORTANCE_ATTR_DROP_EXTERNAL)
        return result;
    if (!atomic_flag_test_and_set(&reported)) {
        static const char line[] = "[steamac-vm] macOS returned a message's importance twice (ignored)\n";
        (void)write(STDERR_FILENO, line, sizeof(line) - 1);
    }
    return KERN_INVALID_TASK;
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement, *original;
} interpose = {(const void *)guarded_command, (const void *)mach_voucher_attr_command};
