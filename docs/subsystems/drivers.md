# Interrupts, PCI and VirtIO devices

## 4. External interrupts and the console

## Interrupt routing

On RISC-V, [device discovery](../../kernel/drivers/irq/discovery.zig) matches each active hardware hart to its enabled `riscv,cpu-intc` node. Supervisor external interrupt 9 in `interrupts-extended` determines the context index. Disabled machine entries still occupy positions. Cater checks the register extent and requires exactly one supervisor destination per CPU. Drivers only accept the selected domain's phandle, valid nonzero source numbers and the correct interrupt cell count. APLIC inputs must specify an active-high level.

The [QEMU machine options](https://www.qemu.org/docs/master/system/riscv/virt.html) select the PLIC or AIA on RISC-V. The AArch64 runner selects GICv3. The x86-64 runner selects Q35 with xAPIC and an I/O APIC.

| Build option | Hardware delivery | Completion |
| --- | --- | --- |
| `-Dirq=plic` (RISC-V default) | A priority and enable bit route a wire to the BSP's supervisor context. | Write the claimed source back to that context. |
| `-Dirq=aplic` | Each enabled source points at a direct supervisor delivery context. | Reading `CLAIMI` consumes the interrupt. The device clears the level. |
| `-Dirq=imsic` | The APLIC's `msi-parent` identifies the supervisor [IMSIC](https://github.com/riscv/riscv-aia/blob/main/kernel/IMSIC.adoc). Each source uses its own number as message identity. | The HAL claims through `stopei`. After all owners acknowledge, [resample the wire](https://github.com/torvalds/linux/blob/master/drivers/irqchip/irq-riscv-aplic-msi.c) to catch a level that remained high. |
| `-Dirq=gicv3` (AArch64 default) | [GICv3](../../kernel/drivers/irq/gicv3.zig) matches redistributors by MPIDR affinity. Each CPU enables its timer PPI and scheduler SGI. The boot CPU owns external routes. | The HAL reads ICC_IAR1_EL1 and writes ICC_EOIR1_EL1 after device service. |
| `-Dirq=ioapic` (x86-64 default) | The [I/O APIC](../../kernel/drivers/irq/ioapic.zig) directs ISA edges and PCI levels to the BSP. The kernel masks both legacy PICs. | The local APIC receives one EOI after the last owner has run. |

The GIC driver accepts one redistributor region with the standard 128 KiB
stride and one three-cell interrupt domain. VirtIO MMIO can use edge-triggered
SPIs. Timer and scheduler interrupts share the IRQ vector but do not inflate
the external count.

On RISC-V, Cater supports one contiguous supervisor file group with `Ssaia` on every hart. `-Dimsic-guests=0` through `7` vary the spacing between the supervisor files. The driver validates the guest stride, identity range and page bounds. Firmware supplies the parent domain's MSI address configuration. The HAL masks interrupts while changing indirect CSR selectors. Each CPU initializes only its own file or context.

The boot CPU publishes [controller state](../../kernel/drivers/irq/platform.zig) after initialization. It registers clients with local interrupts masked. The first client programs the hardware. Further clients add ownership bits to the existing route. The common handler checks the UART, all matching NICs and entropy before completing a claim. Atomic counters feed [`irqstat`](../guides/hardware.md#interrupts) and [`/proc/interrupts`](../userspace/overview.md). One external trap may process several claims. The boot, data and optional import disks use polling. Each active PCI block device has a separate polling record without an interrupt source. IRQ migration, hotplug and multiple interrupt domains remain open.

## NS16550A console

- **Discovery.** The [device tree](../../kernel/drivers/bus/fdt.zig) supplies the UART register range and RX interrupt. On RISC-V `virt` the NS16550A uses IRQ 10. AArch64 `virt` uses the [PL011](../../kernel/drivers/serial/pl011.zig) on IRQ 33. Q35 probes the 16550 I/O ports for COM1 and COM2, with IRQ 4 and IRQ 3 respectively. The BSP enables receive interrupts after mapping registers and installing the controller.
- **Interrupt delivery.** The [driver](../../kernel/drivers/serial/ns16550a.zig) drains at most 64 bytes per claim. It invokes the [terminal receiver](../../kernel/tty/console.zig) without holding a device lock.
- **Input and output.** The serial [line discipline](../../kernel/tty/line.zig) owns all received bytes. The controlling alias shares this queue while associated with the serial console. `read` and readiness waits subscribe before checking committed records, mode and timeouts. No reader polls UART hardware directly. The kernel mirrors output to the NS16550A and Flanterm. Userspace writes expand LF to CR LF when both output processing and newline mapping are enabled.
- **Terminal identity.** Device lookup, enumeration and reverse traversal use the same device list. The reverse walk retains the vnode through the [descriptor name query](../userspace/terminal.md#terminal-control), including across a concurrent close. A renamed FAT file reports its new path through the original descriptor.

## Pseudoterminal lifetime

[Device opens](../../kernel/fs/vfs/mod.zig) can return an instance vnode for one open description. The VFS allocates the file before invoking the device, preserving the descriptor reservation and avoiding an allocation failure after a controlling-session change. The instance retains the path identity for reverse lookup and `fstat`. A second open has independent nonblocking flags. Duplication, fork and [descriptor transfer](../userspace/sockets.md#local-socket-pairs) share one description.

[The multiplexer](../../kernel/tty/pty.zig) publishes a locked slot in `/dev/pts` when a process opens `/dev/ptmx`. A numbered lookup retains that generation's path inode under the lifecycle lock. The last master close removes the name from lookup and directory listings. A slot becomes reusable only after the last slave and retained path reference are gone. Reallocation creates a new inode. An exhausted pool returns `ENOSPC` for a direct open. musl maps this to `EAGAIN` for `posix_openpt`.

## 7. PCIe and VirtIO-PCI

Use `zig build run -Dvirtio-pci=true` to attach both disks, the entropy source and the NIC as modern PCI devices. The `virt` machines default to MMIO. Q35 requires modern PCI. Both modes use the same kernel image and default interactive `.cater/disks/fat32.img`. Shut down the guest before switching modes.

## Enumeration and resource ownership

On `virt` the BSP finds the first enabled `pci-host-ecam-generic` node and validates `reg` and `bus-range`. On Q35 it reads segment zero from MCFG and the fixed PCI0 memory descriptors from the DSDT. Both produce [typed windows](../../kernel/drivers/bus/pci_layout.zig) before [PCI enumeration](../../kernel/drivers/bus/pci.zig) maps one MiB of ECAM per reachable bus and scans multifunction slots. Each numbered bridge must name its own primary bus and a strictly higher secondary bus. Child ranges must fit inside the parent and sibling ranges must be disjoint. A bridge with both downstream numbers zero requests a bus. Bridges in reset and partially initialized or contradictory ranges abort discovery.

[Bus numbering](../../kernel/drivers/bus/pci_buses.zig) uses an explicit depth-first stack bounded by the host bus count. The first pass over each bus reserves all configured sibling ranges, including unused space below their subordinate limits. This follows the [two-pass discovery rule](https://codebrowser.dev/linux/linux/drivers/pci/probe.c.html#1369). A new bridge takes the smallest free interval. Cater writes and verifies the three [bus numbers](https://github.com/torvalds/linux/blob/master/include/uapi/linux/pci_regs.h) together, preserving the secondary latency timer. Once its children are known, its temporary upper bound shrinks to the highest downstream reservation.

If a switch outgrows a gap, the enumerator removes only that speculative subtree and retries in a strictly larger interval. It reuses the ECAM mapping and rereads every function. Configured bridges keep their original numbering. The search never moves a completed sibling. Exhaustion, a failed readback or a later fatal memory error unwinds newly numbered bridges in reverse order while parents still forward configuration transactions. The BSP discards the affected inventory if rollback fails. Successful discovery sorts the functions by bus, slot and function before driver handoff.

[Configuration probing](../../kernel/drivers/bus/pci_config.zig) stops I/O decoding, memory decoding and bus mastering before [measuring BARs](https://wiki.osdev.org/PCI#Address_and_size_of_the_BAR). Type 0 has six slots and type 1 has two. A 64-bit memory BAR occupies a pair. Probes verify restoration of each register and the command word. If a BAR or ROM still holds a probe mask, the function stays disabled. A retained expansion ROM reserves its address even when disabled. EDK2 can leave a size mask in a disabled ROM register. Cater ignores that value only when the host cannot translate it.

The [resource planner](../../kernel/drivers/bus/pci_resources.zig) reserves existing BARs, ROMs and [bridge windows](https://github.com/qemu/qemu/blob/master/hw/pci/pci_bridge.c). It rejects overlaps in both PCI and translated CPU address space. Each placement must fit a host memory window and reach the root through compatible bridge apertures. Ordinary windows can carry prefetchable traffic. The reverse is unsafe. The planner places 32-bit requests first, then 64-bit requests, largest alignment first in each group. It tries free intervals at window and reservation boundaries. It minimizes the growth of 1 MiB-aligned bridge windows and favors high memory on a tie. This is a greedy search. It never relocates an existing BAR.

The BSP allocates a register journal before changing any assignments. It disables decoding and DMA on affected functions, writes and verifies each [configuration register](https://github.com/torvalds/linux/blob/master/include/uapi/linux/pci_regs.h), then restores commands from children to parents with memory forwarding and [upstream DMA](https://codebrowser.dev/linux/linux/drivers/pci/pci.c.html#2042) enabled on the forwarding bridges. The endpoint driver controls its own bus mastering. A rejected update triggers reverse-order rollback. If placement runs out of space or a verified rollback restores a usable configuration, only endpoints with fully routed firmware assignments can bind. Invalid topology, conflicting spans or failed rollback prevent PCI driver handoff.

Before secondary CPUs start, the BSP publishes a [read-only inventory](../userspace/overview.md) with sizes, widths and ownership. `lspci -v` shows which slots and windows changed. The driver uses `pci_layout.zig` to translate BARs, reject cyclic capability lists and check lengths, alignment and notification offsets. PCI interrupt pins are swizzled at each bridge. The root slot and pin select a [wired interrupt](#interrupt-routing) through `interrupt-map-mask` and `interrupt-map` on `virt`. Q35 uses the 128 entries of PRTA and the fixed GSIA through GSIH resources in its DSDT.

## Transport

The [VirtIO PCI transport](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html) in `virtio_pci.zig` recognizes modern device IDs `1af4:1041` (Ethernet), `1af4:1042` (block) and `1af4:1044` (entropy). The common configuration, notification and ISR capabilities are mandatory. Ethernet and block devices also require device-specific configuration space. Each queue gets a 16-bit notification register selected by its offset and the device multiplier. Bus mastering starts after queue setup. With INTx, the NIC and entropy source each acknowledge by reading their ISR byte. The IRQ dispatcher checks both devices before completing a shared line. Block completions remain polled.

The supported machines use coherent identity DMA and a single ECAM host. Q35 has one xAPIC domain with APIC IDs below 64 and one I/O APIC starting at GSI 0. The onboard LPC, SATA and SMBus functions are preserved during the destructive BAR fixture. Hotplug, legacy PCI I/O ports, conventional MSI and interrupt remapping remain unsupported.

## PCI message interrupts

On RISC-V, the PCI host must name the same supervisor `msi-parent` as the [wired APLIC](#interrupt-routing). An IOMMU map or non-identity MSI map disables direct messages. The boot CPU offers each interrupt-driven device the next free identity above the wired range. It uses the supervisor file address at the selected hart's context index, including space for guest files. Only a successful binding consumes the identity. A PCI pin can retain its firmware route even when the device uses a message.

On AArch64 a full identity `msi-map` must reference the active
[interrupt translation service](../../kernel/drivers/irq/its.zig). A flat device
table accepts 16-bit requester IDs. MAPD provisions a private event table,
MAPTI connects event zero to a unique LPI starting at 8192, and collection
zero targets the BSP. The MSI-X data word contains the event number. The
kernel reports the LPI to readers. An unsuccessful probe discards the event
and invalidates the device entry before another function can reuse that LPI.
The BSP serializes property updates with local IRQs masked and waits for SYNC.

On Q35, MSI-X targets the BSP’s physical APIC ID. Source IDs 32 through
37 map to separate local APIC vectors above the ISA and PCI pins. Message
delivery bypasses the I/O APIC. An endpoint without usable MSI-X keeps its
swizzled PCI pin, so dedicated and shared interrupts can coexist.

The [decoder](../../kernel/drivers/bus/pci_layout.zig) checks capability extents, BAR selectors and the full sizes of the [MSI-X table and pending bit array](https://github.com/torvalds/linux/blob/v6.12/include/uapi/linux/pci_regs.h). The two regions must be separate from each other and from the active VirtIO registers. The driver skips malformed lists and devices with a live firmware message configuration. An absent capability, unusable window or unavailable destination allows INTx.

[Binding](../../kernel/drivers/bus/msix.zig) runs after device reset, feature negotiation, queue checks and DMA allocation. At this point bus mastering and INTx are disabled. The driver enables MSI-X under the function mask, saves entry zero, masks the entry and verifies its low address, high address and identity. It maps queue zero and checks [VirtIO vector readback](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html). A failed write restores the entry and control word before INTx can be enabled. Failed restoration stops the probe with bus mastering disabled.

Each Ethernet receiver or entropy producer uses one vector. The driver keeps configuration notifications and polled queues unmapped. It unmasks the vector before the function, then enables DMA after posting the queue. A message claim bypasses both the PCI ISR byte and APLIC level resampling. The [PCI interrupt record](../userspace/native-abi.md#pci-interrupt-inventory) reports the active path. Table addresses stay private to the driver.

## Verification

`zig build test-pci` selects a dedicated test kernel that clears the modern VirtIO BARs before planning. With MSI-X capabilities present it requires eight assignments with the entropy source or six without it. The first boot attaches devices directly. On the second, the NIC sits at `03:00.0` behind a root port and a switch. The fixture clears the three bridge bus ranges from the leaves up. A second root port keeps its firmware range. Cater must assign three downstream ranges, rebuild six forwarding windows and reuse the temporary disk. The nested NIC uses pin IRQ 35 on RISC-V, 38 on Arm or 23 on Q35, or a dedicated message with that pin disabled. With `-Dmsix=false` only the prefetchable window on each bridge is required. This leaves three windows and six BARs with entropy or five without. Both boots run the [storage recovery and paging checks](filesystem.md#verification). The user suites verify paired slots, unchanged display memory, disjoint sibling ranges, route depth, trimmed subordinate limits and `lspci` ownership, selection and errors. Normal builds omit the fixture.

`zig build test-qemu -Dvirtio-pci=true` boots once with a root-bus NIC and again with the NIC behind a PCIe root port. Each boot checks driver transport markers, two PCI disks, one NIC, the configured entropy device count, the expected bridge placement and ten ICMP replies. The second boot must also read the first boot's temporary FAT32 data. On `virt`, `zig build test-qemu` retains the MMIO v1 and v2 checks. On Q35, `-Dmsix=false` exercises both boots with only wired interrupts.

`zig build test-msix` configures four NICs. RISC-V uses seven guest interrupt files per hart. A direct device and a bridged device share IRQ 33 on RISC-V, IRQ 36 on AArch64 or IRQ 21 on Q35. The third device offers one vector and the fourth offers multiple vectors. The runner compares [`irqstat`](../guides/hardware.md#interrupts) records before and after four gateway pings and checks `lspci -v`, `/proc/interrupts` and the shell exit. Repeat with `-Dvirtio-rng=false` to exercise a different enumeration order.

## 8. VirtIO entropy

The BSP claims the first usable [VirtIO entropy device](https://github.com/oasis-tcs/virtio-spec/blob/master/device-types/entropy/description.tex) with a routed interrupt. Device ID 4 has one request queue and no device-specific feature bits. The kernel relies on the host for entropy quality. It has no software pool or independent generator.

The driver posts a single 1024-byte writable descriptor. The [service](../../kernel/drivers/entropy/service.zig) consumes the exact used length under its rank-3 lock, scrubs consumed bytes and reposts only after the last byte. A bad descriptor ID, unexpected index or length outside 1–1024 stops the stream. A timeout leaves the original transfer in flight. Its two DMA pages stay pinned.

Readers register with the I/O waiter before checking readiness. The IRQ handler acknowledges the device and wakes subscribers after releasing the lock. Only the BSP's initial exec may need to poll before the idle thread can sleep. See [the userspace contract](../userspace/overview.md#entropy-and-startup-data) for error handling and tests.
