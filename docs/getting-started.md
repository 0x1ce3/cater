# Build and boot Cater

## Prerequisites

- **Zig** `0.17.1`
- **QEMU** with user networking, a display ROM and the EDK2 firmware for your guest architecture
- **Git**

| Guest | Ubuntu packages | QEMU executable | EDK2 code |
| --- | --- | --- | --- |
| RISC-V 64 (default) | `qemu-system-riscv qemu-efi-riscv64 seabios` | `qemu-system-riscv64` | `RISCV_VIRT_CODE.fd` or `edk2-riscv64-code.fd` |
| AArch64 | `qemu-system-arm qemu-efi-aarch64 seabios` | `qemu-system-aarch64` | `AAVMF_CODE.fd` or `edk2-aarch64-code.fd` |
| x86-64 | `qemu-system-x86 ovmf seabios` | `qemu-system-x86_64` | `OVMF_CODE_4M.fd` or `edk2-x86_64-code.fd` |

Select one row and install those packages. The AArch64 launcher uses
`virt`, Cortex-A76, GICv3 and a device tree. It needs a 64 MiB pflash
image. RISC-V uses 32 MiB banks. The x86-64 launcher uses `q35`, `-cpu max`,
ACPI and PCI VirtIO. Prefer a split 4 MiB OVMF image with a 528 KiB variable store.
Use `OVMF_VARS_4M.fd` or `edk2-i386-vars.fd` if supplied. When a package
ships only the code image, the [runner](../tools/qemu/ovmf.zig) constructs an
empty store in its own scratch file. A 2 MiB split OVMF image requires its
own 128 KiB template. Each guest has separate EFI variables.
Interactive runs share `cater-fat32.img` by default. Each [filesystem choice](guides/storage.md#choosing-a-fat-disk) uses its own image.

## Quick start

```sh
# 1. Enable formatting and message hooks for contributors with Python 3
zig build setup-hooks -j1

# 2. Verify code formatting and run native host unit tests
zig build fmt-check -j1
zig build test -j1

# 3. Build kernel ELF, 65 U-mode programs, musl and GNU loaders, six shared libraries, initrd.tar & 64 MiB GPT/FAT32 UEFI image
zig build -j1

# 4. Run 8 kernel and 279 userspace suites twice on 4 CPUs to check storage, networking and Linux programs
zig build test-qemu -j1

# 5. Launch interactive QEMU booting PID 1 /bin/init -> interactive /bin/sh
zig build run -j1
```

Add `-Darch=aarch64` for Arm or `-Darch=x86_64` for Q35. For example,
`zig build test-qemu -Darch=x86_64 -j1` runs the complete two-boot check.
`zig build initrd -Darch=aarch64 -j1` builds only the guest archive.
Use `zig build -Darch=x86_64 -j1` to install the Q35 image or
`zig build run -Darch=x86_64 -j1` to boot it from the build cache.
The disk images include the target name. The standalone kernel and
`zig-out/img/initrd.tar` belong to the last installed target. To retain
several sets, use separate install prefixes, for example
`zig build -Darch=aarch64 --prefix zig-out/aarch64 -j1`.
Do not start another build while a guest is running.

> `tools/qemu/runner.zig` automatically searches standard Windows (`C:\Program Files\qemu\share\`) and Linux (`/usr/share/qemu-efi-riscv64/`, `/usr/share/AAVMF/`, `/usr/share/OVMF/`, `/usr/share/qemu/`) EDK2 paths. Override with `-Dfw-code=<path>` and `-Dfw-vars=<path>` if installed elsewhere.

To use another QEMU executable without changing your system installation,
run `zig build test-qemu -j1 -Dqemu=/path/to/qemu-system-riscv64`.
Add `-Dfw-dir=/path/to/share` to search only that directory for the code
and its template. Older QEMU bundles can use `edk2-riscv-code.fd` with
`edk2-riscv-vars.fd` or pair AArch64 code with `edk2-arm-vars.fd`.
With explicit paths, a missing file is an error. The launcher prints the
selected pair and never searches another installation for a template.
See [comparing installations](development/testing.md#comparing-installations)
for a repeatable three-guest check.
If a boot produces no serial output, first check the selected executable
with `--version`, then check firmware discovery.

The default initrd omits debug information from the Cater apps. Use `zig build -Duser-symbols=timeout` to keep it for one named app. The kernel's debug settings and runtime safety checks are independent of this option.

After builds and QEMU stop, use `zig build prune -- --dry-run` to preview obsolete files and `zig build prune` to remove them. Under `.zig-cache/o` the tool keeps at least the two newest copies per image, initrd, kernel, app and host tool. This includes Zig's `configurer` and the `prune` tool. Both `test` and `root` executable names reserve as many copies as there are test roots. The running cleaner and compiler outputs still referenced by Zig's manifests are protected. A discarded program takes only its matching objects and debug files with it. Obsolete archives lose their matching run manifests so Zig can rebuild them. The installed image, interactive disk and downloaded dependencies stay in place.
