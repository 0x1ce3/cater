# Physical boards

Choose a board before building an image. A shared instruction set does
not guarantee matching firmware, memory layout or console wiring.

| Board | Tested boot path | Status |
| --- | --- | --- |
| [Milk-V Duo S](milkv_duo_s/README.md) | RISC-V, microSD, OpenSBI and U-Boot FIT | Experimental. One hart, UART shell and RAM filesystem |

## Local board files

Follow the [local state rules](../docs/development/local-state.md).
Use the same `<vendor_model>` name as the board package. Keep the source
tree small and give each board its own build destination.

| Path from the repository root | Contents |
| --- | --- |
| `boards/<vendor_model>/` | Tracked guide, image recipe and tests |
| `.cater/boards/<vendor_model>/firmware/` | Original files from the board or its boot media |
| `.cater/boards/<vendor_model>/verified/` | Cater image last verified by a physical cold boot |
| `.cater/boards/<vendor_model>/logs/YYYY-MM-DD/` | Boot transcripts, command results and optional compressed captures |
| `.cater/boards/<vendor_model>/SHA256SUMS` | Local checksums relative to the board directory |
| `zig-out/boards/<vendor_model>/` | Rebuildable files, including the candidate image |

Build into `zig-out` so a new build leaves the verified image intact.
Update the verified copy and its checksum after a successful hardware
test. Keep large downloads and extracted disk images in temporary storage.
Retain only the required firmware inputs, relevant logs and the source
release details for files that can be downloaded again.

## Serial console

The [Cater serial terminal](../tools/console/main.zig) runs on Windows
and Linux with no external serial library. Connect a compatible adapter
according to the board guide.
Use its actual port name. From the repository root, run one command.

```sh
zig build console -j1 -- COM8
zig build console -j1 -- /dev/ttyUSB0
```

The default is 115200 baud, 8N1 with no flow control. An optional second
argument selects the baud rate. The terminal sends no startup text.
Press Enter after Cater starts to get a prompt. Press Esc to disconnect
without stopping the board. Closing the terminal also releases the port.

To reuse the terminal without running the build, use `zig build console-bin -j1`.
Run `zig-out/bin/cater-console.exe COM8` on Windows or
`zig-out/bin/cater-console /dev/ttyUSB0` on Linux.

## Adding a board

1. Add a package under `boards/<vendor_model>/` with an `__init__.py`,
   a guide, any image recipe and `test_*.py` cases. Add one row above.
   Document the tested board revision, firmware, power, wiring, memory
   limits, recovery steps and how to recognize a successful cold boot.
2. Keep model names, load addresses, firmware configuration names and
   image size limits in the board package. Reuse [FIT helpers](fit.py)
   for U-Boot images with inline data. Follow the
   [local file layout](#local-board-files) for firmware and generated files.
3. Reuse a [boot adapter](../kernel/boot/) when the firmware handoff
   matches. CPU instructions and page table formats belong in the
   [HAL](../kernel/hal/arch/). Discover peripherals by device tree or
   ACPI in [drivers](../kernel/drivers/). Adding a board with supported
   hardware should require no model checks in the kernel.
4. Use synthetic inputs for host tests. Run `python -B scripts/test_checks.py`
   or `python -B -m unittest discover -s boards -t .` from the root.
   Record hardware observations separately from host and QEMU checks.
