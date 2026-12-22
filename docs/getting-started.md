# Build and boot Cater

## Prerequisites

- **Zig** `0.17.1`
- **QEMU** (`qemu-system-riscv64`) with user-mode networking and EDK2 RISC-V 64 UEFI firmware (`edk2-riscv64-code.fd` / `RISCV_VIRT_CODE.fd`)
- **Git**

On Ubuntu 26.04, CI installs the emulator, UEFI firmware and Bochs display ROM with `sudo apt-get install qemu-system-riscv qemu-efi-riscv64 seabios`.

## Quick start

```sh
# 1. Enable formatting and message hooks for contributors with Python 3
zig build setup-hooks

# 2. Verify code formatting and run native host unit tests
zig build fmt-check -j1
zig build test -j1

# 3. Build kernel ELF, 58 U-mode programs, musl loader, two shared libraries, initrd.tar & 64 MiB GPT/FAT32 UEFI image
zig build -j1

# 4. Run 8 kernel and 272 userspace suites twice on 4 harts to check storage, networking and Linux programs
zig build test-qemu -j1

# 5. Launch interactive QEMU booting PID 1 /bin/init -> interactive /bin/sh
zig build run -j1
```

> `tools/qemu_runner.zig` automatically searches standard Windows (`C:\Program Files\qemu\share\`) and Linux (`/usr/share/qemu-efi-riscv64/`, `/usr/share/qemu/`) EDK2 paths. Override with `-Dfw-code=<path>` and `-Dfw-vars=<path>` if installed elsewhere.

To use another QEMU executable without changing your system installation,
run `zig build test-qemu -j1 -Dqemu=/path/to/qemu-system-riscv64`.
If a boot produces no serial output, first check the selected executable
with `--version`, then check firmware discovery.

The default initrd omits debug information from the Cater apps. Use `zig build -Duser-symbols=timeout` to keep it for one named app. The kernel's debug settings and runtime safety checks are independent of this option.

After builds and QEMU stop, use `zig build prune -- --dry-run` to preview obsolete files and `zig build prune` to remove them. Under `.zig-cache/o` the tool keeps at least the two newest copies per image, initrd, kernel, app and host tool. This includes Zig's `configurer` and the `prune` tool. Both `test` and `root` executable names reserve as many copies as there are test roots. The running cleaner and compiler outputs still referenced by Zig's manifests are protected. A discarded program takes only its matching objects and debug files with it. Obsolete archives lose their matching run manifests so Zig can rebuild them. The installed image, interactive disk and downloaded dependencies stay in place.
