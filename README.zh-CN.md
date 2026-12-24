[English](README.md) · [简体中文](README.zh-CN.md)

# Cater

[![CI](https://github.com/0x1ce3/cater/actions/workflows/ci.yml/badge.svg)](https://github.com/0x1ce3/cater/actions/workflows/ci.yml)
[![Cater 源码](https://img.shields.io/badge/Cater_sources-MIT-blue)](LICENSE) [![默认内核](https://img.shields.io/badge/default_kernel-GPLv2-blue)](DISTRIBUTION.md)

Cater 是一个用 Zig 编写的 64 位操作系统。支持 QEMU `virt` 上的 RISC-V 64 和 AArch64，以及 QEMU `q35` 上的 x86-64。默认启动四个 CPU，由 PID 1 管理服务并启动串口 Shell。在同一会话中，可以同时运行 Cater 原生程序和部分 Linux 二进制程序。

在实机上运行 Cater 时，请参阅[板卡指南](boards/README.md)，了解已验证的配置、固件要求和当前限制。

[入门指南](docs/getting-started.md) · [文档索引](docs/README.md) · [开发路线图](docs/roadmap.md) · [贡献指南](CONTRIBUTING.md)

## 主要功能

- **进程管理**支持独立页表、写时复制、抢占式调度、线程和 CPU 亲和性。
- **双系统调用接口**提供原生的权限句柄与进程间通信，并兼容目标架构的部分 Linux 系统调用。兼容性测试覆盖 musl、glibc 和 BusyBox。
- **存储**包括只读启动归档、[内存中的临时 ext2 卷](docs/guides/storage.md#temporary-files)和持久化数据盘。FatFs 提供 [FAT12、FAT16、FAT32 和 exFAT](docs/guides/storage.md#choosing-a-fat-disk)。新建数据盘带有恢复日志。需要 Unix 权限、硬链接和符号链接时，可选用 [ext2、ext3 或 ext4](docs/guides/storage.md#using-ext2)。还可以把 [ISO 9660 或 NTFS 镜像](docs/guides/storage.md#importing-read-only-media)只读挂载到 `/media`，将文件复制到系统内。
- **网络**支持 IPv4、IPv6、多网卡、本地套接字、UDP、TCP 和 DNS。
- **设备管理**支持启动时发现硬件。VirtIO 在 `virt` 上使用 MMIO 或 PCI，在 `q35` 上使用 PCI。中断控制器包括 RISC-V 的 PLIC、APLIC、IMSIC，Arm 的 GICv3 和 ITS，以及 x86-64 的本地 APIC 和 I/O APIC。

默认架构仍为 RISC-V 64。[功能与限制](docs/capabilities.md)列出了已验证的命令和适用范围。

## 环境要求

安装 Git 和 **Zig 0.17.1**。启动镜像还需要支持用户模式网络的 `qemu-system-riscv64`、`qemu-system-aarch64` 或 `qemu-system-x86_64`、对应架构的 EDK2 固件（x86-64 使用 OVMF）和 Bochs 显示 ROM。首次构建会下载固定版本的依赖。

[安装指南](docs/getting-started.md)列出了 Ubuntu 软件包、Windows 固件搜索路径和手动指定固件的方法。

## 快速开始

在宿主机终端执行以下命令。

```sh
git clone https://github.com/0x1ce3/cater.git
cd cater
zig build -j1
zig build run -j1
```

| 客户机 | 构建并启动 | `zig-out/img/` 下的镜像 |
| --- | --- | --- |
| RISC-V 64 | `zig build run -j1` | `cater-riscv64.img` |
| AArch64 | `zig build run -Darch=aarch64 -j1` | `cater-aarch64.img` |
| x86-64 | `zig build run -Darch=x86_64 -j1` | `cater-x86_64.img` |

`-Ddata-fs` 可选 `fat12`、`fat16`、`fat32`（默认）、`exfat`、`ext2`、`ext3` 或 `ext4`。每种格式使用独立的数据盘。例如，`zig build run -j1 -Ddata-fs=ext4` 使用 `.cater/disks/ext4.img`。

`zig build`、`test` 和 `test-qemu` 使用相同的 `-Darch` 选项。同一宿主机上的构建和虚拟机请依次运行。

出现 `cater:/$` 提示符后，在虚拟机里试试这些命令。

```sh
ps
ls /bin
busybox uname -a
netinfo -a
echo Cater > /data/hello
cat /data/hello
```

关机后 `/tmp` 中的文件会消失，`/data` 中的文件默认保存在宿主机的 `.cater/disks/fat32.img` 中，下次交互启动时仍可读取。请先停止 QEMU，再[离线检查数据盘](docs/guides/storage.md#checking-a-data-disk)。

若项目根目录已有 `cater-<格式>.img`，启动器会就地复用。两处都有同格式磁盘时，启动器会停止并提示冲突。需要保存串口日志时，加上 `-Dserial-log=true`，日志写入 [`.cater/logs/`](docs/development/local-state.md)。

## 测试

```sh
zig build fmt-check -j1
zig build test -j1
zig build test-qemu -j1
```

默认镜像包含 Linux 运行环境。需要在 Shell 中运行 [Linux 测试探针](docs/guides/linux.md)或 `utest` 时，请使用 `zig build run -Dprobes=true -j1`。`zig build test-services -j1` 使用独立临时磁盘启动日常镜像。

宿主测试无须启动 QEMU。集成测试会使用临时数据盘启动两次，验证内核、用户态程序和写入中断后的恢复行为。同一宿主机上的 QEMU 测试请依次运行。平台测试脚本可以在两个 QEMU 版本之间互换固件，并离线复核保存的日志。

[全部测试命令](docs/development/testing.md) · [对比 QEMU 和固件版本](docs/development/testing.md#comparing-installations) · [持续集成](docs/development/ci.md)

## 目录结构

| 路径 | 内容 |
| --- | --- |
| [abi](abi/) | Cater Native ABI 和 Linux ABI 定义 |
| [boards](boards/README.md) | 各板卡的镜像打包、接线说明和实机验证 |
| [build](build/) 和 [config](config/) | 构建步骤、Limine 菜单及根文件系统默认配置 |
| [kernel](kernel/) | Cater Kernel、启动流程、驱动和内核集成测试 |
| [userspace/sdk](userspace/sdk/) | Cater SDK 和用户程序入口 |
| [init](userspace/init/) 和 [shell](userspace/shell/) | PID 1、服务控制和交互式 Shell |
| [apps](userspace/apps/) 和 [services](userspace/services/) | 按功能分类的命令和常驻服务 |
| [tests](userspace/tests/) 和 [probes](userspace/probes/linux/) | 用户态测试套件和 Linux 测试程序 |
| [tools](tools/) 和 [scripts](scripts/) | 离线磁盘工具、镜像构建、QEMU、检查及工程自动化 |

## 深入了解

- [内核架构](docs/architecture/overview.md)和[多核同步](docs/architecture/concurrency-and-smp.md)
- [Linux 系统调用](docs/userspace/linux-abi.md)和[原生接口](docs/userspace/native-abi.md)
- [网络命令](docs/guides/networking.md)、[文件操作](docs/guides/io.md)和[持久化存储](docs/guides/storage.md)
- [运行 GNU 程序，测试 glibc 线程和多地址 futex 等待](docs/guides/linux.md#gnu-programs)
- [使用 `svc` 管理开机自启动、服务依赖和就绪通知](docs/guides/services.md)
- [Shell 与终端会话](docs/guides/terminal.md)和[系统监控](docs/guides/monitoring.md)

## 参与开发

[贡献指南](CONTRIBUTING.md)介绍了分支、测试和提交规范。[开发路线图](docs/roadmap.md)列出了待完成的工作。

## 许可证

Cater 自有源码使用 [MIT 许可证](LICENSE)。默认内核和 ext 工具链接了 lwext4 的 GPL 模块，默认内核还包含 NTFS-3G。分发时须遵循 GPLv2 并提供对应源码。可用 `-Dext4=false` 排除这些 GPL 模块和 NTFS-3G。两种构建的发布要求、源码收集方式及启动镜像内独立组件的说明见[分发指南](DISTRIBUTION.md)。
