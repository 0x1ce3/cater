# Boot Cater on the Milk-V Duo S

The Duo S uses the SG2000 RISC-V application core and Milk-V's microSD
firmware. Keep `fip.bin` on the card for DRAM initialization, OpenSBI and
U-Boot. Build a separate `boot.sd` for Cater. The default QEMU disk uses
[Limine](../../docs/architecture/boot-and-hal.md) and cannot replace these files.

## Prepare the console

1. With power disconnected, record the board revision and set the boot
   switch to RISC-V. Use the [Duo S pinout and switch diagram](https://milkv.io/docs/duo/getting-started/duos)
   to locate pin 1 on J3. J4 uses 1.8 V logic.
2. Use a USB-to-TTL adapter with **3.3 V signal levels**. Disconnect both
   USB cables before wiring. Leave the adapter's power pins disconnected.
   For a receive-only capture, connect only ground and the board's TX pin.
3. Connect the adapter to the host. Open its new serial port at 115200 baud,
   8 data bits, no parity, 1 stop bit and no flow control. Start logging
   before connecting the board's USB-C power cable.

| Duo S physical pin on J3 | Adapter | Purpose |
| --- | --- | --- |
| 6 (GND) | GND | Common ground |
| 8 (UART0 TX) | RXD | Capture boot output |
| 10 (UART0 RX) | TXD | Optional input for an interactive console |

Close other serial terminals. Use the [shared serial console](../README.md#serial-console)
with the port assigned to the adapter. Choose the appropriate example.

```sh
zig build console -j1 -- COM8
zig build console -j1 -- /dev/ttyUSB0
```

Leave the U-Boot countdown alone for an automatic boot.
If Cater is already running, press Enter for a fresh prompt. Press Esc to
close the port without stopping the board. Use a terminal with XMODEM
support for the optional RAM transfer.

For a quick wiring check, power the board without a card. A ROM line
beginning with `C.SCS` indicates RISC-V. If it starts with `B.SCS`,
disconnect power and check the switch. A board without boot media can
retry eMMC and reset. If the text is garbled, save the raw bytes and
check the wiring and serial settings before interpreting the errors.

With one host USB port, use a separate [5 V, 1 A supply](https://milkv.io/duo-s)
on the board's USB-C port. Disconnect board power before
swapping the serial adapter for the card reader. After ejecting the card,
reconnect the adapter and check its port number before the next capture.

### Can USB-C replace the serial adapter?

The current Cater image uses UART0 for the console. USB-C can power the
board, but connecting it to a PC does not expose the shell. The adapter
owns the existing COM port. The [Duo S USB ports](https://milkv.io/docs/duo/getting-started/duos)
share one data path. Using Type-C for data excludes Type-A host mode.
The [vendor USB network](https://milkv.io/docs/duo/getting-started/setup)
depends on software in the Linux image.

The tested device tree enables `cvitek,cv182x-usb` in OTG mode. The
original Linux boot identified a DWC2 controller. A USB console would
need a device-mode driver and a CDC ACM function connected to the terminal.
Windows can assign a COM port through its [built-in serial driver](https://learn.microsoft.com/windows-hardware/drivers/usbcon/usb-driver-installation-based-on-compatible-ids).
Keep UART0 available to capture OpenSBI, U-Boot and early kernel failures
before a USB device can enumerate.

## Check the firmware

On Windows, compare the disk list with and without the reader. Decline any
prompt to format or repair a partition. If the card already contains Duo S
RISC-V firmware, keep a copy of its original `boot.sd` for the device
tree and try the existing card first. If you need to preserve other
contents, back up the card before overwriting them.

1. Only if preparing a fresh card, confirm which physical disk may be
   overwritten. Use `milkv-duos-musl-riscv64-sd_v2.0.1.img.zip` from the
   [Milk-V v2.0.1 release](https://github.com/milkv-duo/duo-buildroot-sdk-v2/releases/tag/v2.0.1).
   Follow the [microSD instructions](https://milkv.io/docs/duo/getting-started/boot)
   to write and verify the extracted image on the confirmed card. Writing
   the image replaces the partition table. Leave any onboard eMMC alone.
2. Eject the card safely, insert it in the unpowered board and start the
   serial capture. Power the board via USB-C.
3. Let the board boot unattended. Save the text from the first ROM line
   through the Linux login prompt or the last output before a stall.
   Include any OpenSBI and U-Boot banners, memory ranges and device tree
   messages. Stop recording before entering credentials.

## Build a Cater FIT

Use the [local file layout](../README.md#local-board-files). Keep the
original RISC-V `boot.sd` and `fip.bin` from this card in
`.cater/boards/milkv_duo_s/firmware/`. The packer reads only the original
`boot.sd`. The complete vendor disk image is unnecessary for a rebuild.

Run these commands from the repository root with Zig 0.17.1 and Python 3
with the standard `lzma` module. Use `python3` if needed on Linux.

```sh
zig build opensbi -Doptimize=ReleaseSmall -Dext4=false -j1 --prefix zig-out/boards/milkv_duo_s
zig objcopy -O binary zig-out/boards/milkv_duo_s/bin/cater-sbi.elf zig-out/boards/milkv_duo_s/cater.bin
python -B -m boards.milkv_duo_s.pack zig-out/boards/milkv_duo_s/cater.bin .cater/boards/milkv_duo_s/firmware/boot.sd zig-out/boards/milkv_duo_s/boot.sd
```

The [packer](pack.py) checks the board model and the original
device tree hash. It keeps the configuration name expected by the SD boot
command and packages the tree and Cater under separate SHA-256 hashes.
U-Boot displays `OS: Linux` because that FIT tag selects its RISC-V S-mode
calling convention. The executable is the Cater Kernel. The embedded
archive contains Cater programs and configuration files. The compatibility
fixtures from the QEMU image are omitted.

To check the direct entry independently, run the same flat binary on
a single QEMU hart. Exit QEMU before starting another local build.

```sh
qemu-system-riscv64 -machine virt -m 512M -smp 1 -bios default -kernel zig-out/boards/milkv_duo_s/cater.bin -nographic -nic none
```

## Boot from RAM

Interrupt the U-Boot countdown with a space. At the `soph#` prompt check
`bdinfo`, `printenv sdboot uImage_addr` and `help loadx`. The commands below
assume that this firmware loads the FIT at `0x81800000` in free RAM.

1. Enter `loadx 81800000` and send the new `boot.sd` with the terminal's
   XMODEM-1K file transfer at 115200 baud. Wait for U-Boot to report the size.
2. Run `iminfo 81800000`. Check for `Cater Kernel` and successful verification
   of both the kernel and the device tree.
3. Run `bootm 81800000#config-sg2000_milkv_duos_musl_riscv64_sd`.
   Look for `Cater Kernel booting`, the scheduler, PID 1 and `cater:/$`.
   Use LF as the terminal line ending. Try `echo hello` and `ps`.

After the RAM test, copy `zig-out/boards/milkv_duo_s/boot.sd` over
`boot.sd` on the card's FAT volume. Leave `fip.bin` and the other
partitions in place. Check the size and SHA-256 after writing, eject
the card and cold boot without interrupting the countdown. Once the
shell works, save that image as `.cater/boards/milkv_duo_s/verified/boot.sd`
and update the local checksums. Cater runs from the embedded archive and
has no driver for persistent storage on this board.

## Handoff limits

The [Sv39 entry](../../kernel/hal/arch/riscv64/entry_sbi.S) runs on the
boot hart. The linked image including BSS and stack must fit in 16 MiB.
The DTB must follow it in the same 1 GiB physical window below 4 GiB.
The [boot adapter](../../kernel/boot/opensbi.zig) uses contiguous RAM
between the kernel and the first reservation, DTB or bank boundary. It
leaves the firmware at the start of DRAM alone.

The [SBI console](../../kernel/hal/arch/riscv64/sbi.zig) handles early output.
The firmware selects `serial0` through `/chosen/stdout-path`. The
[serial driver](../../kernel/drivers/serial/console.zig) uses the device
tree's 32-bit access width and four-byte register stride for the DesignWare
UART. The controller uses a two-cell level-high PLIC interrupt specifier.

## Hardware verification

The tested SG2000 board reached the Cater shell on one RISC-V hart
with OpenSBI 0.9 and U-Boot 2021.10. An initial RAM boot stalled when
the UART activated. Preserving the firmware line settings and clearing
DesignWare busy interrupts allowed startup to complete. Both XMODEM
transfer to RAM and an unattended microSD cold boot then passed.

The kernel managed 314 MiB of RAM. The shell ran as a child of PID 1,
reported `/dev/console` and accepted commands. UART interrupt 44 rose
from 48 to 134 claims during testing. Process listings, uptime, pipes
and temporary file operations worked. Ethernet, USB device mode, a
hardware entropy source and runtime microSD access remain unavailable.
