//! Layer 0 RV64I test images. Only the test kernel copies these into isolated user pages.

// Raw RV64I machine code executed in hardware U-mode (SPP=0):
//   1. `addi tp, zero, 0x123` (0x12300213) — intentionally clobber user x4/tp
//   2. `lui  t0, 0x80000`     (0x800002b7) — t0 = 0xffffffff80000000 (kernel .text)
//   3. `ld   t1, 0(t0)`       (0x0002b303) — attempt illegal U-mode read of kernel page!
/// Clobber tp and attempt a forbidden kernel read.
pub const rogue_umode_code = [_]u32{
    0x1230_0213,
    0x8000_02B7,
    0x0002_B303,
};

// Raw RV64I U-mode machine code exercising BOTH personalities in one process:
//   1. `addi a7, zero, 172` (SYS_getpid)     -> ecall -> a0 = pid (1)
//   2. `mv   s1, a0`                         -> save pid
//   3. `lui  a7, 0xCA7E0` (SYS_sys_info)     -> a0 = 0 (invalid NULL ptr) -> ecall -> a0 = -14 (-EFAULT)
//   4. `addi a0, a0, 14`                     -> 0 if -EFAULT matched
//   5. `add  a0, a0, s1`                     -> 1 if both getpid()==1 and sys_info(0)==-EFAULT!
//   6. `addi a0, a0, 41`                     -> 42
//   7. `addi a7, zero, 94` (SYS_exit_group)  -> ecall
/// Exit with 42 only if the Linux and native calls return the expected values.
pub const dual_syscall_code = [_]u32{
    0x0AC0_0893, // addi a7, zero, 172 (SYS_getpid)
    0x0000_0073, // ecall
    0x0005_0493, // addi s1, a0, 0
    0xCA7E_08B7, // lui  a7, 0xCA7E0 (sign-ext -> low 32 bits; clear upper 32 next!)
    0x0208_9893, // slli a7, a7, 32
    0x0208_D893, // srli a7, a7, 32 (a7 = 0x0000_0000_CA7E_0000 = SYS_sys_info)
    0x0000_0513, // addi a0, zero, 0 (NULL ptr -> must return -14 = -EFAULT)
    0x0000_0073, // ecall
    0x00E5_0513, // addi a0, a0, 14 (0 if a0 == -14)
    0x0095_0533, // add  a0, a0, s1 (1 if pid == 1)
    0x0295_0513, // addi a0, a0, 41 (42 if both checks succeeded!)
    0x05E0_0893, // addi a7, zero, 94 (SYS_exit_group)
    0x0000_0073, // ecall
};
