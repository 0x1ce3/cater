//! Layer 0 machine-code probes for isolated ring-three test processes.
//! The test kernel copies only these immutable instruction sequences.

/// Replace the user GS selector and attempt to load the kernel text page.
pub const rogue_umode_code = [_]u8{
    0x31, 0xc0, 0x8e, 0xe8, // xor eax,eax and mov gs,ax
    0x48, 0xc7, 0xc0, 0, 0, 0, 0x80, // sign-extended kernel address
    0x48, 0x8b, 0, 0x0f, 0x0b, // load or fail with UD2
};

/// Combine Linux getpid and native sys_info(NULL) into exit status 42.
pub const dual_syscall_code = [_]u8{
    0xb8, 39, 0, 0, 0, 0x0f, 0x05, // getpid
    0x48, 0x89, 0xc3, // save pid in rbx
    0x31, 0xff, 0xb8, 0, 0, 0x7e, 0xca, 0x0f, 0x05, // sys_info(NULL)
    0x48, 0x8d, 0x7c, 0x18, 55, // rdi = rax + rbx + 55
    0xb8, 231, 0, 0, 0, 0x0f, 0x05, 0x0f, 0x0b, // exit_group
};
