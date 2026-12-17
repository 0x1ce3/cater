[English](README.md) | [简体中文](README.zh-CN.md)

# Cater

**Cater** 是一个使用 **Zig 0.17.1** 编写的 64 位多架构**混合内核（Hybrid Kernel）操作系统**。当前阶段以 **RISC-V 64（`riscv64`，S-mode）** 与 QEMU `virt` 平台作为首发验证环境，并从底层架构起严格隔离硬件抽象层，为后续扩展 **`x86_64`**、**`aarch64`** 与 **`loongarch64`** 预留清晰接口。

## 核心架构特性

- **混合内核范式**：底层基于微内核核心原语（每核抢占式线程调度、同步原语、统一引用计数内核对象、带权限掩码的能力句柄表与双向 Channel IPC），上层支持模块化内核态执行体子系统及可插拔系统调用人格层（原生 Object/Capability ABI + 规划中的 POSIX/Linux 兼容层）。
- **双层多架构硬件抽象层（HAL）**：
  - **CPU/ISA 静态契约层（`src/hal/arch/<arch>`）**：通过 Zig `comptime` 编译期契约校验与零虚表开销静态分发，封装 CSR、MMU 页表、Trap 入口、上下文切换与 Per-CPU 寄存器；核心内核代码严禁出现 `builtin.cpu.arch` 分支判断。
  - **板级与外设动态驱动层（`src/drivers/`）**：通过设备树（`libfdt` DTB，同时在 `BootInfo` 中预留 ACPI 接口）在运行时动态发现硬件拓扑，并通过 VTable 驱动接口统一接入（NS16550A 串口、PLIC 中断控制器、Flanterm 帧缓冲终端、SiFive Test 关机/测试退出设备）。
- **64 位高半核 + 全物理内存直映（HHDM）**：内核运行于高半核地址空间（`0xFFFFFFFF80000000`，`.code_model = .medany`），自动适配 Sv48/Sv39 分页模式，切换至内核自有页表并强制执行 W^X（写/执行互斥）段权限保护。
- **工业级三层内存管理**：
  1. **物理内存管理（PMM）**：基于 HHDM 的页帧元数据数组（`PageFrame`，含原子引用计数）+ 侵入式伙伴系统（Buddy Allocator，支持 `4 KiB`–`4 MiB` 连续页分配）。
  2. **内核堆（Kernel Heap）**：Size-Class Slab 分配器与专用对象缓存，实现标准 `std.mem.Allocator` 接口。
  3. **虚拟内存（VMM）**：架构无关的 `VmObject`（VMO）与基于 `std.Treap` 的 `VmAddressRegion`（VMAR）地址区间树，与底层 HAL 页表彻底解耦。
- **Day-1 原生多核（SMP）**：默认在 QEMU 4 核（`-smp 4`）下验证，采用 RISC-V `tp`（`x4`，通过 `reserve_x4` 保留）绑定 Per-CPU 状态、严格的 7 级锁顺序层级、IRQ-save Ticket 自旋锁、SBI 核间中断（IPI）以及带 4 KiB 不可访问保护页（Guard Page）的内核线程栈。
- **务实复用成熟生态轮子**：通过 `build.zig.zon` 精确锁定外部无依赖轮子——跨架构 UEFI 引导器 **Limine**（`v11.2.1-binary`）、ANSI 帧缓冲终端 **Flanterm**（`v3.0.2`）、官方设备树解析库 **dtc/libfdt**（`v1.8.1`），并内置纯 Zig 编写的 GPT+FAT32 UEFI 启动镜像生成器（`tools/mkimage.zig`），无需在 Windows/Linux 上安装 `mtools` 或 `xorriso`。

## 环境依赖

- **Zig** `0.17.1`
- **QEMU**（`qemu-system-riscv64`）及其自带的 EDK2 RISC-V 64 UEFI 固件（`edk2-riscv64-code.fd` / `RISCV_VIRT_CODE.fd`）
- **Git**

## 快速开始

```sh
# 1. 配置本地 Git pre-commit 格式化检查钩子
zig build setup-hooks

# 2. 检查代码格式并运行主机端单元测试
zig build fmt-check
zig build test

# 3. 编译内核 ELF 并生成 64 MiB GPT+FAT32 UEFI 启动磁盘镜像
zig build

# 4. 在无头 QEMU（4 核 SMP）中运行内核集成自检测试套件
zig build test-qemu

# 5. 启动交互式 QEMU（同时展示 Flanterm 图形终端与串口日志输出）
zig build run
```

> **固件路径说明**：`tools/qemu_runner.zig` 会自动探测 Windows（`C:\Program Files\qemu\share\`）和常见 Linux（`/usr/share/qemu-efi-riscv64/`、`/usr/share/qemu/`）的 EDK2 固件路径。如需手动指定，可传入 `-Dfw-code=<路径>` 与 `-Dfw-vars=<路径>`。

## 架构与工程文档

项目架构设计文档、代码规范与注释均采用英文维护：

- [AGENTS.md](AGENTS.md) — 贡献者与 AI 协作工程手册
- [docs/architecture.md](docs/architecture.md) — 混合内核分层架构与演进路线图
- [docs/boot-and-hal.md](docs/boot-and-hal.md) — Limine 引导隔离、`BootInfo` 契约与多架构移植指南
- [docs/memory-management.md](docs/memory-management.md) — HHDM、Buddy PMM、Slab 内核堆与 VMAR/VMO 设计
- [docs/concurrency-and-smp.md](docs/concurrency-and-smp.md) — Per-CPU 状态、7 级锁层级与 SMP 调度器设计
- [docs/object-and-ipc.md](docs/object-and-ipc.md) — 统一引用计数对象、能力句柄表与 Channel IPC 设计
- [docs/coding-style-and-git.md](docs/coding-style-and-git.md) — Zig 代码规范、注释原则与 Git 分支工作流

## 许可证

本项目采用 [MIT License](LICENSE) 开源许可。
