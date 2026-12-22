//! Layer 0 AArch64 test programs. Only the test kernel copies these into
//! isolated EL0 code pages, with no writable alias in user space.

/// Overwrite TPIDR_EL0 and attempt a forbidden load from kernel text.
pub const rogue_umode_code = [_]u32{
    0xd2802460, // mov x0, #0x123
    0xd51bd040, // msr tpidr_el0, x0
    0x92800001, // mov x1, #-1
    0xd3618021, // lsl x1, x1, #31
    0xf9400020, // ldr x0, [x1]
    0xd4200000, // brk #0
};

/// The Linux PID and the native null-pointer error must combine to exit 42.
pub const dual_syscall_code = [_]u32{
    0xd2801588, // mov x8, #172
    0xd4000001, // svc #0
    0xaa0003f3, // mov x19, x0
    0xd2b94fc8, // mov x8, #0xca7e0000
    0xaa1f03e0, // mov x0, xzr
    0xd4000001, // svc #0
    0x9100dc00, // add x0, x0, #55
    0x8b130000, // add x0, x0, x19
    0xd2800bc8, // mov x8, #94
    0xd4000001, // svc #0
};
