# Entropy, interrupts and PCI devices

For examples that use `musl-test`,
boot with `zig build run -Dprobes=true -j1`. Keep any other options shown
for the example. See [boot configurations](../getting-started.md#boot-configurations).

## Entropy

The default QEMU launch supplies a VirtIO entropy device. Run these commands in the guest to check startup data across fork and exec, then print a separate 16-byte sample.

```sh
musl-test --entropy
busybox head -c 16 /dev/urandom | busybox od -An -tx1
```

Use `zig build test-services -Dvirtio-rng=false` to check two normal boots without the device. In that configuration the kernel omits `AT_RANDOM` and both random device files. See [entropy and startup data](../userspace/overview.md#entropy-and-startup-data) for the supported flags and failure cases.

## Interrupts

On x86-64, run `zig build run -Darch=x86_64 -j1`. Q35 uses PCI,
the local APIC and an I/O APIC. Compare `lspci -v` and `irqstat` in this
guest with a second run using `-Dmsix=false` to see wired routing.

RISC-V defaults to the PLIC. On AArch64 run `zig build run -Darch=aarch64 -Dvirtio-pci=true -j1` to use GICv3 and ITS. On [QEMU virt](https://www.qemu.org/docs/master/system/riscv/virt.html) with AIA support, try direct APLIC delivery or route wired interrupts through per-hart IMSIC files. The host options select hardware. The RISC-V kernel discovers the controller and its supervisor contexts from the device tree.

```sh
zig build run -Dirq=aplic
zig build run -Dirq=imsic -Dimsic-guests=3 -Dvirtio-pci=true
```

Inside Cater, compare the NIC's claim count before and after a gateway ping. Use IRQ 10 for the RISC-V serial port, IRQ 33 for the Arm PL011 or IRQ 4 for Q35 COM1.

```sh
irqstat
ping
irqstat -i 10 -d 250ms -n 4
cat /proc/interrupts
```

[`irqstat`](../../userspace/apps/monitoring/irqstat.zig) shows each source once with the destination CPU, hardware hart, controller context and attached devices. `-i` selects a decimal source. `-d` alone takes two samples. `-n` includes the first sample, whose delta is zero. A shared line can wake multiple devices. The `EXT` row counts external trap entries, each of which may drain several sources. See [interrupt routing](../subsystems/drivers.md#interrupt-routing) for details.

### PCI interrupt modes

With PCI, the Ethernet receive queue and the entropy queue can each send an MSI-X message directly to the boot CPU. Use `-Dirq=imsic` on RISC-V, the default GICv3 on Arm or the default APIC on Q35. Use `lspci -v` to see the active IRQ, queue, vector, table size and disabled INTx pin. A device that uses INTx reports the reason for fallback. `irqstat` distinguishes `MSI-X` from `wired`. The writable disk and network transmit queue use polling.

```sh
zig build test-msix
zig build test-pci -Dirq=imsic -Dimsic-guests=3
zig build test-links -Dirq=imsic -Dvirtio-pci=true -Dmsix=false
```

Run `zig build test-msix -Darch=aarch64 -j1` to check ITS delivery or `zig build test-msix -Darch=x86_64 -j1` to check local APIC delivery. `test-msix` selects its own [mixed configuration](../subsystems/drivers.md#pci-message-interrupts). Two NICs share a pin, one exposes a single MSI-X vector and one offers several. All four must receive gateway replies and increase their claim counts. For other tests and interactive boots, `-Dmsix=false` removes the capability on PCI network and entropy devices.

## PCIe devices

By default, the disks, network adapter and entropy source use VirtIO-MMIO. To attach them as modern PCI devices, run the following command on the host.

```sh
zig build run -Dvirtio-pci=true
```

Run `lspci` in the guest to list the host bridge, display controller, two VirtIO disks, network adapter and entropy source. `netinfo` and `ping` work in either mode. Both modes reuse the same `.cater/disks/fat32.img` by default. Shut down with `poweroff` before switching modes.

Use `lspci -v` to see the size and width of each memory BAR, the bridge windows and which assignments Cater made at boot. A bridge line such as `Buses 01-03 kernel` means Cater assigned that downstream range. A `firmware` label marks an existing assignment. Select one function with the bus, slot and function shown by `lspci`, for example `lspci -s 00:00.0 -v`. A BAR marked `unassigned` prevents the endpoint from binding to a driver.

`zig build test-pci` clears the VirtIO memory assignments in a test kernel and checks that Cater can restore access to the disks, NIC and optional entropy source. The second boot places the NIC behind three PCIe bridges. The test clears their bus numbers and both forwarding windows on each bridge, retaining a fourth root port's firmware range. Keep the default entropy device enabled for the [GNU runtime](../userspace/overview.md#gnu-runtime).

`zig build test-qemu -Dvirtio-pci=true` tests direct and bridged Ethernet on a temporary disk. To select a specific QEMU binary, add `-Dqemu=<path>` to the run or test command. See the [PCIe driver notes](../subsystems/drivers.md#7-pcie-and-virtio-pci) for supported hardware.
