[English](README.md) | [简体中文](README.zh-CN.md)

# Cater Kernel

Cater 是用 Zig 0.17.1 编写的 64 位操作系统内核，目前运行在 QEMU `virt` 的 RISC-V 64 位平台上。启动后，`/bin/init` 会打开交互式 Shell。

[开发路线图](docs/roadmap.md) · [当前功能和限制](docs/roadmap.md#current-capabilities) · [待开发项目](docs/roadmap.md#open-work)

## 主要功能

- 内核默认在四个硬件线程上进行**抢占式调度**。用户程序可以使用 Linux RISC-V 系统调用子集，也可以通过 Cater 原生接口使用能力句柄、共享内存和通道 IPC。
- **根文件系统** `/` 来自只读启动归档，`/tmp` 使用内存，`/dev` 提供控制台等设备，`/proc` 提供进程和系统统计，`/data` 挂载独立的 FAT32 数据盘。
- **用户态程序**位于 `/bin`，包括 `init`、`sh`、`ls`、`cp`、`cmp`、`find`、`cat`、`mmap`、`truncate`、`echo`、`ping`、`netinfo`、`netstat`、`nslookup`、`httpget`、`echod`、`muxd`、`tcp`、`udp`、`udpechod`、`lspci`、`irqstat`、`threads`、`fdcat`、`events`、`timeout`、`time`、`date`、`touch`、`stat`、`prlimit`、`taskset`、`nice`、`renice`、`chrt`、`tty`、`script`、`scriptreplay`、`ps`、`pfiles`、`top`、`free`、`uptime`、`vmstat`、`setsid` 和 `utest`。Shell 支持管道、输出重定向、`cd`、`pwd`、`mkdir`、`rmdir`、`rm`、`mv`、`sync` 和 `sysinfo`。
- **伙伴分配器和 Slab 分配器**分别管理物理页和内核堆。进程拥有独立的页表，支持写时复制、W^X 和保持 `SUM=0` 的用户内存拷贝。
- **Limine** 提供启动信息。内核通过设备树发现串口、中断控制器、PCIe 主桥和 VirtIO-MMIO 设备，通过 Flanterm 输出图形控制台。架构相关代码集中在 HAL 中。

## 环境依赖

- **Zig** `0.17.1`
- **QEMU**（`qemu-system-riscv64`，需支持用户模式网络）及其自带的 EDK2 RISC-V 64 UEFI 固件（`edk2-riscv64-code.fd` / `RISCV_VIRT_CODE.fd`）
- **Git**

Ubuntu 26.04 的 CI 环境使用 `sudo apt-get install qemu-system-riscv qemu-efi-riscv64 seabios` 安装模拟器、UEFI 固件和 Bochs 显示设备的 ROM。

## 快速开始

```sh
# 1. 配置本地 Git pre-commit 格式化检查钩子
zig build setup-hooks

# 2. 检查代码格式并运行主机端单元测试
zig build fmt-check
zig build test

# 3. 编译内核 ELF、58 个用户态程序、musl 加载器、两个共享库、initrd.tar 及 64 MiB GPT+FAT32 UEFI 启动镜像
zig build

# 4. 四核 QEMU 启动两次，每次运行 8 组内核测试和 272 组用户态测试，验证文件持久化、网络收发和 Linux 程序
zig build test-qemu

# 5. 启动交互式 QEMU（引导 PID 1 /bin/init -> 交互式 /bin/sh，同时展示 Flanterm 与串口）
zig build run
```

> `tools/qemu_runner.zig` 会自动探测 Windows（`C:\Program Files\qemu\share\`）和常见 Linux（`/usr/share/qemu-efi-riscv64/`、`/usr/share/qemu/`）的 EDK2 固件路径。如需手动指定，可传入 `-Dfw-code=<路径>` 与 `-Dfw-vars=<路径>`。

默认启动包省略了 Cater 用户程序的调试信息。需要调试某个程序时，用 `zig build -Duser-symbols=timeout` 指定程序名即可。内核的调试设置和运行时安全检查不受影响。

构建和 QEMU 结束后，可以用 `zig build prune -- --dry-run` 预览过期文件，再用 `zig build prune` 清理。`.zig-cache/o` 内的启动镜像、initrd、内核、用户程序和主机工具按文件名各保留至少两份。其中包括 Zig 的 `configurer` 和项目的 `prune` 工具。以 `test` 和 `root` 命名的测试程序分别按测试入口总数保留。正在执行的清理程序和构建清单仍引用的编译产物会额外保留。清理旧程序时只会带走同目录下的配套调试文件和目标文件。清理旧镜像和归档时还会移除对应的生成记录，确保 Zig 能重新构建。已安装镜像、交互数据盘和下载的依赖都会保留。

## 静态 Linux 程序

运行 `zig build run` 后，在 Cater 的 Shell 里执行以下命令。第一条应输出 `musl-test passed`，管道和最后一次读取都应输出 `hello Cater`。

```sh
musl-test
busybox echo hello Cater | busybox cat
busybox echo hello Cater > /tmp/message
busybox cp /tmp/message /data/message
busybox ls -1 /data
busybox cat /data/message
```

运行 `musl-test --signals` 可以检查信号处理、进程控制和阻塞 I/O 中断。以下 BusyBox 脚本会依次输出 `caught` 和 `hello Cater`。外层 Cater Shell 会将双引号里的脚本作为一个参数传入。

```sh
busybox sh -c "trap 'echo caught' USR1; kill -USR1 $$; /bin/echo hello Cater | /bin/cat"
```

镜像包含一个[用 musl 编译的 C 程序](user/linux/musl_test.c)和固定版本的 RISC-V 64 BusyBox 1.37.0。Zig 会自动构建测试程序并提取 BusyBox，无需安装 Docker 或额外的交叉编译器。直接输入 `cp`、`cat` 和 `ls` 仍会运行 Cater 自带的命令。已验证的功能和限制见 [Linux 用户态兼容性说明](docs/userspace-and-syscalls.md#static-linux-programs)。

## 动态链接的 Linux 程序

在 Cater 终端执行以下命令，可以检查共享库，并试用 Alpine 的动态链接版 BusyBox。

```sh
dynamic-test
/lib/ld-musl-riscv64.so.1 --list /bin/dynamic-test
/usr/bin/busybox sh -c 'echo dynamic | /bin/cat'
```

第一条会输出 `musl dynamic linking passed`。第二条会列出启动依赖 `libcounter.so` 和 `libc.so`。测试程序还会在运行时打开 `libplugin.so`。最后一条输出 `dynamic`。直接输入 `busybox` 仍会运行 `/bin` 下的静态版本。已验证的功能和限制见[动态链接说明](docs/userspace-and-syscalls.md#dynamic-linux-programs)。

## 线程

运行 `zig build run`，在 Cater 里执行以下命令。

```sh
threads 8
musl-test --threads
dynamic-test --threads
musl-test --futex
dynamic-test --lifecycle
```

[`threads`](user/apps/threads.zig) 使用 [Cater SDK](user/lib/thread.zig) 创建 1 到 16 个工作线程，列出进程 ID、线程 ID、所在 CPU 和亲和性掩码。默认四核配置下，第一条命令最后会输出 `Joined 8 workers on 4 CPUs`。

静态和动态 Linux 测试程序都支持 `--threads`、`--futex` 和 `--lifecycle`。生命周期测试会让子进程尝试写入另一线程刚改为只读的页面，预期先看到该子进程的异常警告，然后输出 `musl lifecycle passed`。如果数据盘可写，还可以运行 `musl-test --thread-mappings`。它会在 `/data` 创建临时文件，检查多个线程并发缺页后的数据回写，再删除文件。具体范围见[线程与 futex 说明](docs/userspace-and-syscalls.md#threads-and-futexes)。

## 调度与优先级

用 [`nice`](user/apps/nice.zig) 降低新命令的 CPU 份额，用 [`renice`](user/apps/renice.zig) 为已有线程设置绝对 nice 值，用 [`chrt`](user/apps/chrt.zig) 查看和修改调度策略。可以在默认的四核环境里试试以下命令。

```sh
nice
nice -n 5 chrt -p 0
taskset 2 nice -n 5 chrt -bR 0 ps -L -t -p 0
prlimit --nice=20: nice -n 8 nice -n -8 nice
musl-test --sched-stats
```

第三条命令在 CPU 1 上运行，`ps` 会显示 `BATCH*` 和 `+5`。星号表示已开启派生时重置特权设置。第四条允许子命令将 nice 值恢复到 0。最后一条让两个计算线程在 CPU 2 上竞争，再交换优先级，打印两轮各自得到的 CPU 时间。nice 分别为 0 和 5 时，连续运行几秒后的时间比应接近 3 比 1。

把 `renice 6 -p TID` 或 `chrt -bp 0 TID` 中的 TID 换成已有线程号即可在线修改。用 `chrt -ap PID` 可以查看整个进程的线程。[调度器](docs/userspace-and-syscalls.md#scheduling-and-priority) 支持普通、批处理和空闲策略。提高优先级或退出空闲策略受 nice 限额约束。当前尚未开放实时和截止时间调度。

## CPU 亲和性

用 [`taskset`](user/apps/taskset.zig) 指定命令及其工作线程能在哪些 CPU 上运行。默认四核环境下，第一条命令会显示 `0-3`。十六进制掩码 `2` 只允许 CPU 1，第三条命令把 8 个工作线程分配到 CPU 0 和 2。

```sh
taskset -pc 0
taskset 2 threads 4
taskset -c 0,2 threads 8
ps -L -t
musl-test --migrate
dynamic-test --remote-affinity
```

`ps -L` 列出线程 ID、所在 CPU、有效掩码、迁移次数、调度策略、nice 值和状态。加 `-t` 可查看 CPU 毫秒数。把 `taskset -pc 1,3 TID` 中的 TID 换成实际线程号即可在线改绑。用 `-apc` 加进程号可以逐个修改快照里的全部线程，失败时会报告对应的线程号，已成功的更改会保留。编号 0 表示命令自身。

阻塞中的线程会保留原来的等待，在回到用户态前完成迁移。因此设置掩码后，CPU 列有时会短暂显示旧值。[CPU 亲和性](docs/userspace-and-syscalls.md#cpu-affinity) 按线程生效。目前尚未实现自动负载均衡和 CPU 热插拔。

## 事件描述符

在 Cater 中运行 [`events`](user/apps/events.zig)，可以测量定时器唤醒延迟，以及唤醒工作线程并收到回复的往返耗时。

```sh
events
events 10 5
musl-test --epoll
dynamic-test --epoll-wait
```

两个参数依次是采样次数和周期毫秒数，取值范围均为 1–1000，默认采样 5 次、周期 100 毫秒。每行显示经过的周期数、距最近到期时刻的延迟，以及通过两个 eventfd 往返的耗时。时间以微秒为单位。`missed` 统计每次读取中额外合并的到期次数。宿主机负载和控制台输出都会影响结果。

[SDK](docs/userspace-and-syscalls.md#event-descriptors) 还支持单次定时器、事件计数器和 epoll。`echod` 和 `muxd` 的默认事件循环共用这套等待机制。

## 限时运行命令

`timeout` 默认限制实际经过的时间，加 `--cpu` 可以限制 CPU 用时。下面的休眠命令能正常结束，持续循环的 shell 则会在用完 CPU 额度时被终止。

```sh
echo hello | timeout 2s cat
timeout -v -k 200ms 100ms busybox sleep 5
time -v timeout --cpu 100ms busybox sleep 0.35
timeout -v --cpu 50ms busybox sh -c 'while :; do :; done'
musl-test --itimer
dynamic-test --cpu-timers
musl-test --signalfd
dynamic-test --timeout
```

[`timeout`](user/apps/timeout.zig) 按单调时钟计时，默认单位是秒，支持 `ms`、`s`、`m`、`h` 后缀。时长为零时不限时。超时先发 `TERM`（可用 `-s` 指定），默认再等一秒（可用 `-k` 修改），仍未退出就发 `KILL`。默认向直接子进程转发 `HUP`、`INT` 和 `TERM`。加 `-g` 可以为命令单独建组，在宽限期内即使组长先退出，仍会处理留在组内的进程。超时返回 124。加 `--preserve-status` 可保留子进程的退出码，信号终止时返回 128 加信号编号。监控出错、无法执行和找不到命令分别返回 125、126 和 127。

`--cpu` 通过[进程定时器](docs/userspace-and-syscalls.md#interval-and-posix-timers)累计直接子进程所有线程的用户态和内核态 CPU 时间。它启动的其他进程单独计时。休眠或等待输入时，实际经过的时间可能很长。`-g` 只扩大接收信号的范围，计时对象仍是直接子进程。`-k` 指定的宽限期始终按实际经过的时间计算。

## CPU 时间和资源统计

[`time`](user/apps/time.zig) 分别显示实际经过的时间（`real`）、用户态 CPU 时间（`user`）和内核态 CPU 时间（`sys`），单位为秒。休眠一秒的命令只占用很少的 CPU 时间。多个线程同时运行时，累计 CPU 时间可以超过实际经过的时间。

```text
time -p busybox sleep 1
time -v threads 8
ps -t -s 0
busybox time -v echo sample
musl-test --cpu-clocks
dynamic-test --child-usage
musl-test --vfork
dynamic-test --spawn
```

默认格式和 `-p` 都保留六位小数。`-v` 还显示 CPU 占用率、峰值常驻内存（KiB）、缺页次数、上下文切换和退出码。结果写入标准错误，命令输出仍可接管道。统计包含命令已经回收的后代进程。命令被信号终止时返回 128 加信号编号，启动失败时的退出码与 [`timeout`](#限时运行命令) 相同。

用 `ps -t` 查看进程累计使用的 CPU 毫秒数。采样时进程已经被回收，时间栏会显示短横线。两套 BusyBox 都能运行 `time`。详见[统计范围](docs/userspace-and-syscalls.md#cpu-time-and-resource-usage)和[进程启动](docs/userspace-and-syscalls.md#process-launch)。

## 资源限制

[`prlimit`](user/apps/prlimit.zig) 依次显示资源名、软上限和硬上限。用 `-p PID` 查看已有进程，或在限制参数后加上要运行的命令。当前 shell 的上限保持不变。

```sh
prlimit
prlimit -p 1 --nofile
prlimit --nofile=8: --fsize=4096 -- prlimit --nofile --fsize
prlimit --nofile=7: busybox sh -c 'ulimit -n'
time -v prlimit --cpu=1:2 busybox sh -c 'while :; do :; done'
musl-test --limits
dynamic-test --file-limits
```

单个数值同时设置软硬上限。`8:` 只改软上限，`:20` 只改硬上限。硬上限允许时可用 `unlimited`。进程一旦降低硬上限，就不能自行调高。`nofile` 限制新分配的描述符编号，`fsize` 按字节限制文件增长，`cpu` 按秒累计进程所有线程的 CPU 用时。`nproc` 和 `sigpending` 限制当前共享用户的任务数和信号队列额度。详见[资源限制及错误处理](docs/userspace-and-syscalls.md#resource-limits)。

## 内存限制

`ps -m` 按 KiB 显示虚拟内存、驻留内存、私有可写数据、初始栈和驻留峰值。加上 `-t` 可以同时查看 CPU 用时。`-p 0` 只显示本次运行的 `ps` 进程。

```sh
ps -m
ps -t -m -p 0
prlimit --stack=131072: ps -m -p 0
prlimit --as=16777216: --data=4194304: --stack=131072: busybox sh -c 'ulimit -s; ulimit -d; ulimit -v'
musl-test --vm-limits
dynamic-test --vm-race
```

第三条命令会用 128 KiB 的栈启动 `ps`。BusyBox 的三行输出应为 `128`、`4096` 和 `16384`，单位是 KiB。`prlimit` 的内存参数按**字节**填写。`--as` 限制所有已映射的地址范围，包含尚未读入内存的文件页。`--data` 限制堆、线程栈等私有可写数据。`--stack` 决定下一次启动程序时的初始栈大小，默认为 64 KiB，最高 1 MiB。调整上限不会改变当前程序已有的栈。详见[内存限制和启动错误](docs/userspace-and-syscalls.md#memory-limits)。

## 系统时间

```sh
date
date -u +%FT%T.%NZ
date --rtc
date -d @0 -I
date -d 2000-02-29 +%s
busybox hwclock -ru
busybox grep btime /proc/stat
```

[`date`](user/apps/date.zig) 默认显示 UTC。用 `-d` 转换带小数的 Unix 秒数，或解析 `2024-02-29T12:00:00Z` 这样的日期。`-I` 只显示日期，`date --help` 列出支持的格式。`--rtc` 直接读取硬件时钟。

[系统时钟](docs/userspace-and-syscalls.md#wall-clock-and-deadlines) 优先从设备树中的 RTC 获取时间。没有 RTC 时使用固件日期，固件提供的日期可能过时。两者都不可用时，Unix 时间从零开始。时钟只读，开机时长、超时和 CPU 计时独立于日期。

用 `zig build run -Dclock=firmware` 跳过硬件，或用 `-Dclock=uptime` 同时跳过硬件和固件。这两种模式下都没有硬件时钟节点。`test-qemu` 两次启动都把虚拟 RTC 设到闰日，交互启动默认采用宿主机的当前日期。

## 系统监控

在 Cater 终端里可以直接运行以下命令。

```sh
uptime
free -h
vmstat 250ms 4
top -b1n2 -d 250ms -l 6
top -m -p 1
cat /proc/interrupts
dynamic-test --system-cpu
busybox top -bn1
```

[`top`](user/apps/top.zig) 在首次显示前采样两次。前台交互时输入 `1` 切换分核显示，`m` 按常驻内存排序，`p` 按 CPU 使用率排序，`q` 退出。每次输入后按回车。`-p 0` 选择监控程序自身。`-b` 批处理或输出重定向时默认只显示一次，可以用 `-n` 指定次数。进程 CPU 使用率以占满一个核心为 100%，多线程程序可以超过 100%。读数暂时不可用或缺少上一轮采样时会显示短横线。

[`uptime`](user/apps/uptime.zig) 显示已运行时间和 1、5、15 分钟平均负载。[`free`](user/apps/free.zig) 的 `-b`、`-k`、`-m` 分别按字节、KiB、MiB 显示，`-h` 自动选择单位。已用内存包含文件缓存和 Slab 占用。[`vmstat`](user/apps/vmstat.zig) 第一行显示开机以来的平均速率，后续各行显示采样间隔内的速率。显示次数包含第一行，只给间隔时持续运行到中断。两个监控命令都支持小数秒、`ms` 和 `s`。

[监控 SDK](user/lib/monitor.zig)、[系统文件](docs/userspace-and-syscalls.md#system-monitoring) 和 Linux `sysinfo` 共用统计数据。上面的负载测试把四个线程分别绑定到四个核心，其中两个线程的 nice 值为正。可以对比运行前后 `/proc/stat` 的用户态和 nice 时间。

## 查看进程和打开的文件

在 Cater 终端里运行以下命令。交互启动时 PID 1 是 `init`。

```sh
ls /proc
cat /proc/1/status
ls /proc/1/task
pfiles -v 1
pfiles -v | cat
busybox ps -T -o pid,ppid,etime,comm,args
busybox lsof
busybox readlink /proc/self/exe
```

[`pfiles`](user/apps/pfiles.zig) 按文件描述符列出打开的文件。省略 PID 或传入 `0` 时查看自身。用管道把结果传给 `cat`，可以看到描述符 1 指向管道。加 `-v` 可以查看字节偏移、八进制标志和 inode 号。文件名里的控制字符会转义，已经消失或频繁更换的目标会显示为 `[unavailable]`。

[`/proc`](docs/userspace-and-syscalls.md#process-inspection) 里的 `self` 和 `thread-self` 分别指向发起访问的进程和线程。最后一条命令会显示 `/bin/busybox`。重新打开记录才能刷新内容。`cmdline` 保存启动时的参数，各参数以零字节分隔。当前系统只有一个用户，所有进程都能看到这些参数，请避免把密码放进命令行。

## 进程组和会话

在 Cater 的 shell 里运行以下命令，可以查看进程关系、创建独立会话并限制整组命令的运行时间。

```sh
ps
ps -p 1
ps -g 0
setsid -w ps -s 0
setsid -f -w echo done
timeout -g -v -k 100ms 400ms busybox sh -c '(trap "" TERM; exec /bin/busybox sleep 5) & wait'
```

[`ps`](user/apps/ps.zig) 按 PID 排序显示进程号、父进程号、进程组、会话、线程数、状态和命令。用 `-p`、`-g`、`-s` 分别按进程、进程组、会话筛选，参数为零时取 `ps` 自身的对应编号。`running` 包括等待输入的进程，`stopped` 表示暂停，`zombie` 表示已退出、等待父进程回收。

[`setsid`](user/apps/setsid.zig) 让命令在新会话里运行。如果当前进程是组长或指定了 `-f`，它会先创建子进程。加 `-w` 可等待子进程并返回其退出码。最后一行示例中，shell 收到 `TERM` 退出，工作进程忽略 `TERM`，宽限期结束后收到 `KILL`。另建会话的后代会离开受监控的进程组。详见[进程组和子进程等待接口](docs/userspace-and-syscalls.md#process-groups-and-child-waits)。

## 伪终端

在 Cater shell 中，[`tty -v`](user/apps/tty.zig) 显示标准输入所在的终端、窗口大小和会话信息。`tty -s` 通过退出状态判断输入是否为终端。`tty -a` 查看串口和已分配的伪终端。

```sh
tty -v
busybox script -q -c 'tty -a' /tmp/session
cat /tmp/session
tty -a
musl-test --pty-session
dynamic-test --pty-pressure
```

在没有其他伪终端的环境里，录制文件会同时列出 `/dev/console` 和 `/dev/pts/0`，两者的会话号和前台进程组不同。录制结束后再执行 `tty -a`，就只剩串口。`OPEN` 统计从端独立打开的次数，`IN` 和 `OUT` 分别显示可读输入和排队输出的字节数。

系统最多同时支持 [16 对伪终端](docs/userspace-and-syscalls.md#pseudoterminals)，每对独立处理行编辑、信号、读取超时和流量控制。`/bin/sh -c` 使用镜像内的 BusyBox ash 执行脚本。在交互环境中直接运行 `sh` 会启动 Cater shell。

## 录制和回放终端会话

直接运行 [`script`](user/apps/script.zig) 会在新终端打开 Cater shell，输入 `exit` 结束录制。输出默认写到 `/tmp/typescript`。要在重启后保留录像，请将正文和时间表都放在 `/data` 下。

```sh
script -qet /tmp/demo.tim /tmp/demo.out -- tty -v
scriptreplay --check /tmp/demo.tim /tmp/demo.out
scriptreplay -d 2 -m 1 /tmp/demo.tim /tmp/demo.out
script -qat /tmp/demo.tim /tmp/demo.out -c 'echo done'
busybox scriptreplay /tmp/demo.tim /tmp/demo.out 4
```

第一条命令录下新终端的设置。[`scriptreplay --check`](user/apps/scriptreplay.zig) 校验时间表和总字节数，不显示录像内容。第三条命令以两倍速播放，单次等待最多一秒。使用 `-m0` 可跳过等待。最后两条命令向原录像追加内容，再用静态 BusyBox 回放。

`script -q` 隐藏提示信息，`-e` 返回命令的退出状态，`-f` 每写入一块就同步文件。终端回显和控制序列也会被录下，请妥善保存文件，仅回放可信内容。详见[会话行为和文件格式](docs/userspace-and-syscalls.md#recording-and-playback)。

## 终端和作业控制

运行 `zig build run`，在 QEMU 串口终端输入 `cat | cat`，按 **Ctrl+Z** 暂停整条管道。把下面的 `%1` 换成 shell 显示的作业编号。

```sh
jobs
bg %1
wait %1
fg %1
```

第一个 `cat` 在后台尝试读终端时，整条管道会再次暂停。用 `fg` 把它调回前台，输入一行，再按 **Ctrl+C** 中断管道。**Ctrl+\** 发送退出信号。输入为空时，**Ctrl+D** 结束本次读取。如果此时位于 shell 提示符，PID 1 会在 shell 退出后重新启动它。

```sh
busybox sleep 60 &
jobs
kill -STOP %1
wait %1
bg %1
kill %1
wait %1
busybox tty
busybox stty -a
musl-test --terminal
dynamic-test --terminal-jobs
```

在命令或管道末尾加上未被引号包围的 `&`，即可在后台运行外部程序。[shell](user/apps/shell_jobs.zig) 可同时管理 16 个作业，每条管道最多八个命令。省略编号时，`fg` 和 `bg` 选择最近启动且尚未结束的作业。`wait` 不带参数时等待各作业结束或暂停。按 **Ctrl+C** 中断等待会保留后台作业。`kill` 接受正整数 PID 或带 `%` 前缀的作业编号，默认发送 `TERM`。

**退格键** 删除一个字符，**Ctrl+W** 删除一个单词，**Ctrl+U** 清空当前行，**Ctrl+V** 原样输入下一个字节。shell 的命令行上限为 256 字节。暂停的程序重新回到前台时会恢复自己的[终端设置](docs/userspace-and-syscalls.md#terminal-control)。程序被中断后，shell 会恢复输入和回显。可用 `timeout -g 30 cat` 体验限时交互。

## 本地套接字

一个进程可以把已打开的文件交给另一个进程。在系统内运行下面的命令。

```sh
fdcat -v /etc/motd
fdcat /bin/fdcat > /tmp/copy
cmp /bin/fdcat /tmp/copy
musl-test --local
dynamic-test --rights
dynamic-test --local-life
```

`fdcat` 先创建子进程。父进程随后打开文件，通过本地顺序包套接字发送描述符，再关闭自己的副本。子进程核对发送者身份，把文件内容写到标准输出。`-v` 会在标准错误中显示两个进程的 PID、收到的描述符和字节数。`cmp` 比较成功时没有输出。

两个独立程序也可以通过[命名本地套接字](docs/userspace-and-syscalls.md#named-local-sockets)连接。下面利用 shell 管道同时启动两端，文件描述符通过套接字传递，文件内容由接收端输出。

```sh
fdcat --send @demo /etc/motd | fdcat -v --listen @demo
fdcat --send /tmp/handoff /bin/fdcat | fdcat --listen /tmp/handoff > /tmp/copy
cmp /bin/fdcat /tmp/copy
netstat -x
musl-test --unix
dynamic-test --unix-dgram
dynamic-test --unix-life
```

`@demo` 是抽象名。使用 `/tmp` 下的路径会创建套接字节点，`ls` 用 `s` 标记它。接收端最多等 3 秒，接收一个连接。正常退出或超时时，只有原节点仍在原路径下才会删除它。`netstat -x` 显示本地端点、待接收连接、排队的数据量和文件数。执行完上面的命令后，列表为空表示两端都已关闭。

[本地套接字 SDK](user/lib/local.zig) 支持字节流、数据报和顺序包的套接字对及命名端点。每个方向最多排队 8 段，每段最多 4096 字节。描述符归属、进程凭据和截断行为见[控制消息说明](docs/userspace-and-syscalls.md#local-socket-pairs)。

## 随机数

QEMU 默认提供 VirtIO 随机数设备。进入 Cater 后执行以下命令，第一条验证 `fork` 和 `exec` 前后的启动随机数据，第二条另取 16 字节，以十六进制显示。

```sh
musl-test --entropy
busybox head -c 16 /dev/urandom | busybox od -An -tx1
```

在宿主机运行 `zig build test-qemu -Dvirtio-rng=false` 可验证没有该设备时的启动流程。此时内核会省略 `AT_RANDOM` 和两个随机数设备文件。支持的参数和错误处理见[随机数与进程启动](docs/userspace-and-syscalls.md#entropy-and-startup-data)。

## 中断

Cater 默认使用 PLIC。如果 [QEMU virt](https://www.qemu.org/docs/master/system/riscv/virt.html) 支持 AIA，可以让 APLIC 直接投递中断，也可以通过各个硬件线程的 IMSIC 投递。下面的选项切换模拟硬件，同一份内核会从设备树识别控制器和监管态上下文。

```sh
zig build run -Dirq=aplic
zig build run -Dirq=imsic -Dimsic-guests=3 -Dvirtio-pci=true
```

在 Cater 中执行下面的命令，可以比较网关应答前后的网卡中断计数。QEMU 的 IRQ 10 对应串口。

```sh
irqstat
ping
irqstat -i 10 -d 250ms -n 4
cat /proc/interrupts
```

[`irqstat`](user/apps/irqstat.zig) 按中断源列出目标 CPU、硬件线程、控制器上下文和所有共享设备。`-i` 指定十进制中断号。只给 `-d` 时采样两次，`-n` 包含第一次采样，首次增量为零。一次共享中断可能唤醒多个设备。`EXT` 统计外部中断陷入次数，一次陷入可以处理多个中断源。详见[中断路由](docs/vfs-and-drivers.md#interrupt-routing)。

### PCI 中断模式

同时使用 `-Dirq=imsic` 和 `-Dvirtio-pci=true` 时，网卡接收队列和随机数队列可以各自向目标硬件线程发送 MSI-X 消息。`lspci -v` 显示实际中断号、队列、向量、表容量和已停用的 INTx 引脚。回退到 INTx 的设备会显示原因。`irqstat` 用 `MSI-X` 和 `wired` 区分两条路径。数据盘和网卡发送队列继续轮询。

```sh
zig build test-msix
zig build test-pci -Dirq=imsic -Dimsic-guests=3
zig build test-links -Dirq=imsic -Dvirtio-pci=true -Dmsix=false
```

`test-msix` 使用固定的[四网卡配置](docs/vfs-and-drivers.md#pci-message-interrupts)。两张网卡共享一个引脚，一张只提供一个 MSI-X 向量，另一张提供多个向量。测试要求四个网关都有应答，且对应中断计数增长。其他测试和交互启动可以加 `-Dmsix=false`，让 PCI 网卡和随机数设备不提供 MSI-X 能力。

## PCIe 设备

默认启动时，两个磁盘、网卡和随机数设备使用 VirtIO-MMIO。要改用 VirtIO-PCI，在宿主机运行以下命令。

```sh
zig build run -Dvirtio-pci=true
```

进入 Cater 后执行 `lspci`，可查看主桥、显示控制器、两个 VirtIO 磁盘、网卡和随机数设备的总线地址、设备编号和中断号。两种模式都可以使用 `netinfo` 和 `ping`，并共用同一个 `cater-data.img`。切换模式前请执行 `poweroff` 关机。

执行 `lspci -v` 可查看各内存 BAR 的容量、位宽、桥转发窗口及分配来源。桥下的 `Buses 01-03 kernel` 表示内核分配了 `01` 至 `03` 这段总线号，`firmware` 表示沿用固件分配。用 `lspci` 输出的总线号、插槽号和功能号可以筛选单个设备，例如 `lspci -s 00:00.0 -v`。若 BAR 标有 `unassigned`，内核会跳过该设备的驱动绑定。

执行 `zig build test-pci` 可在专用测试内核中清除 VirtIO 内存分配，再验证 Cater 能否重新分配资源并使用两个磁盘、网卡和随机数设备。第二次启动时，网卡位于三级 PCIe 桥后，测试会同时清空这三座桥的总线编号和各自的两个内存转发窗口，并验证另一座根端口仍保留固件原先分配的总线号。可加 `-Dvirtio-rng=false` 验证未挂载随机数设备的情况。

执行 `zig build test-qemu -Dvirtio-pci=true` 可在临时数据盘上测试网卡直连和经过 PCIe 桥的两种配置。启动或测试时可加 `-Dqemu=<路径>` 指定 QEMU 可执行文件。详见 [PCIe 驱动说明](docs/vfs-and-drivers.md#7-pcie-and-virtio-pci)。

## 网络

执行 `zig build run` 后，在 Cater 的 Shell 中运行以下命令。

```sh
netinfo
netstat
ping
ping 10.0.2.2
nslookup example.com
ping example.com
```

`netinfo` 显示本机回环流量、DHCP 租约、地址、网关、DNS 服务器和收发计数。默认配置通常会分配 `10.0.2.15/24`。`ping` 不带参数时探测虚拟网关。域名解析默认查询 A 记录，使用 [`-6`](#ipv6-流连接与-dns) 查询 AAAA 记录。外部域名解析和 ICMP 回包取决于宿主机网络环境。

`httpget` 通过[阻塞式流套接字](docs/userspace-and-syscalls.md#ipv4-stream-sockets)发送 HTTP/1.0 请求，输出状态行、响应头和正文。支持域名、IPv4 地址和带方括号的 IPv6 地址，仅支持明文 HTTP。每个地址族各有 16 个 TCP 槽位，供主动发起和被动接收的连接共用。运行 [`netstat`](docs/userspace-and-syscalls.md#network-diagnostics) 可查看监听端口、TCP 连接状态、收发队列大小和已绑定的 UDP 端口。要在本机试用，请在仓库根目录的另一个终端中运行 `python -m http.server 8080 --bind 127.0.0.1 --directory docs`，然后在 Cater 中运行以下命令。

```sh
httpget http://10.0.2.2:8080/roadmap.md > /data/roadmap.txt
cat /data/roadmap.txt
```

[网络自测](docs/vfs-and-drivers.md#network-tests)使用两个不同的 DHCP 子网，在宿主机 `127.0.0.1:53535` 启动 UDP 和 TCP 测试服务，在 53536 端口启动第二个 UDP 服务。QEMU 将宿主机回环地址的 TCP 53536 端口转发到虚拟机的 2222 端口，将 UDP 53537 端口转发到 2223 端口。测试无需访问公网。同一台宿主机上的 QEMU 测试请依次运行。

### 多网卡

在宿主机执行 `zig build run -Dnet-links=2`，即可启动带两张网卡的 Cater。两张网卡接入[独立的 QEMU 子网](docs/vfs-and-drivers.md#multiple-ethernet-links)。使用 PCI 时加上 `-Dvirtio-pci=true`。默认挂载一张网卡，最多支持四张。使用 `-Dvirtio-net=false` 启动时仍可使用回环接口。

| 接口 | 编号 | 虚拟机 IPv4 地址 | 网关 | IPv6 前缀 |
| --- | --- | --- | --- | --- |
| `eth0` | 1 | `10.0.2.15/24` | `10.0.2.2` | `fec0::/64` |
| `lo` | 2 | `127.0.0.1/8` | 本机 | `::1/128` |
| `eth1` | 3 | `10.42.1.42/16` | `10.42.0.2` | `fec1::/64` |
| `eth2` | 4 | `10.43.1.43/16` | `10.43.0.2` | `fec2::/64` |
| `eth3` | 5 | `10.44.1.44/16` | `10.44.0.2` | `fec3::/64` |

进入 Cater 后等待 DHCP 分配地址，IPv6 地址显示 `preferred` 后即可使用。

```sh
netinfo -a
netinfo -6 -i eth1
ping -I eth1
ping -6 fe80::2%eth1
busybox ifconfig -a
busybox route -n
busybox route -A inet6 -n
busybox arp -an
cat /proc/net/dev
```

`ping`、`nslookup`、`httpget`、`tcp`、`udp`、`echod`、`udpechod` 和 `muxd` 都可以在其他参数前加 `-I 接口名`。例如 `-I lo` 可以将服务限制在回环接口上。IPv6 地址中的区域编号必须与显式选择的接口一致。未指定接口时，内核依次选择本机地址、最长匹配前缀和默认网关。详见[接口绑定与诊断](docs/userspace-and-syscalls.md#network-interfaces)。

在宿主机依次执行 `zig build test-links` 和 `zig build test-links -Dvirtio-pci=true`。每项测试都先在无网卡环境下检查回环接口，再挂载两张网卡。测试使用临时数据盘，宿主机回环地址的 TCP 和 UDP 端口均为 53535。PCI 测试把第二张网卡挂在桥后，与第一张网卡共享中断。

### 路由查询

`netinfo -r` 默认列出 IPv4 路由，加 `-6` 查看 IPv6，加 `-a` 同时查看两者。再指定一个数字地址，就能查询内核会选择的路由。查询本身不会发包。以下示例使用[双网卡配置](#多网卡)。

```sh
netinfo -r -a
netinfo -r -6 -i eth1
netinfo -r 10.42.0.2
netinfo -r -i eth1 192.0.2.1
netinfo -r fe80::2%eth1
busybox ip link show dev eth1
busybox ip addr show dev eth1
busybox ip route show dev eth1
busybox ip -6 route get fec1::2
busybox ip neigh show dev eth1
```

例如，`netinfo -r -i eth1 192.0.2.1` 会输出 `192.0.2.1 via 10.42.0.2 dev eth1 src 10.42.1.42 metric 1`。只有需要经过网关的目标才会显示 `via`。查询带作用域的 IPv6 地址时，可在 `%` 后写接口名。两个版本的 BusyBox 和 [Cater SDK](user/lib/routes.zig) 共用[只读 Linux 路由套接字](docs/userspace-and-syscalls.md#linux-route-netlink)。没有网卡时，`netinfo -r -a` 仍能显示本地路由。

### IPv4 回环

DHCP 分配地址前就可以进行本机通信。使用 `zig build run -Dvirtio-net=false` 可以不挂载网卡启动。以下命令都在 Cater 内运行，先将服务放到后台，再启动相应的客户端。

```sh
ping localhost
udpechod 2468 1 &
udp --info 127.1.2.3 2468 hello
echod 2469 4 &
tcp --bench localhost 2469 65539 4
netinfo
```

[回环路由](docs/vfs-and-drivers.md#ipv4-loopback)覆盖 `127.0.0.1` 到 `127.255.255.254`，也包括 DHCP 分给本机的地址。`127/8` 的数据包使用 `lo` 的接口编号 2，发给本机以太网地址的数据包会保留所属网卡的编号，供服务回包。每条本机 TCP 连接占用 16 个流槽位中的两个。挂载网卡时，监听通配地址的服务也能接收外部连接。若只允许本机访问，请在[套接字程序](docs/userspace-and-syscalls.md#local-ipv4-addresses)中绑定具体的回环地址。

### 广播和组播

下面的命令在回环接口上收发组播消息，用 `zig build run -Dvirtio-net=false` 启动也能运行。

```sh
udp --listen --info --interface lo 239.1.2.3 43123 1 30000 &
netstat -g
udp --send --interface lo --ttl 7 239.1.2.3 43123 hello
wait
```

等 `netstat -g` 显示 `239.1.2.3 on lo` 后再发送。监听端会打印 `ifindex=2 ttl=7` 和消息 `hello`，收到一个包或等待 30 秒后退出。监听命令的最后两个参数分别是收包数量和每个包的超时时间，默认收一个包，超时 2000 毫秒。

可用 `eth0` 或本机 IPv4 地址选择组播接口。组播 TTL 设为 0 时只在本机投递，`--no-loop` 关闭发出组播包的本机回送。接收广播时监听 `0.0.0.0`。向 `255.255.255.255` 或当前子网广播地址发送时，需要有效的 DHCP 租约，并显式使用 `udp --send --broadcast`。每个套接字最多加入 8 个组，接收队列可容纳 4 个数据报。详见[套接字选项](docs/userspace-and-syscalls.md#broadcast-and-multicast)和[投递规则](docs/vfs-and-drivers.md#ipv4-group-delivery)。

在宿主机运行 `zig build test-groups` 可验证以太网收发。测试使用临时盘启动虚拟机，分配 `192.0.2.42/24`，再通过[隔离对端](tools/group_link.zig)验证广播、组播和 IGMP 查询。测试报文不会发到物理局域网。

### IPv6 地址与数据报

`netinfo -6` 显示地址状态、路由器、通告的 DNS 服务器、MTU、邻居表和流量计数。即使没有网卡，`lo` 也有 `::1`。接入以太网后，等地址显示 `preferred` 再使用链路本地地址或自动配置的地址。`ping -6` 不带目标时会探测路由器。

```sh
netinfo -6
ping -6 ::1
ping -6
udp -6 --listen --info ff02::ca7e%lo 43126 1 10000 &
netstat -6
udp -6 --send --interface lo --ttl 7 --tos 9 ff02::ca7e 43126 hello
wait
```

接收端会打印目的地址、接口、跳数限制、流量类别、到达时间和 `hello`。`%eth0` 或 `%1` 表示以太网，`%lo` 或 `%2` 表示回环。通过 `zig build run -Dvirtio-net=false` 启动时跳过路由器探测即可。`musl-test --ipv6-race` 和 `dynamic-test --ipv6-multicast` 都能在无网卡模式下运行。

在宿主机运行 `zig build test-ipv6`，通过隔离以太网对端验证[邻居发现与路由](docs/vfs-and-drivers.md#ipv6-discovery-and-routing)。添加 `-Dvirtio-pci=true` 可覆盖 PCI 网卡。[IPv6 套接字](docs/userspace-and-syscalls.md#ipv6-datagram-sockets)使用独立端口表。每个数据报须装入一帧，MTU 为 1500 时最多可发 1452 字节载荷。

### IPv6 流连接与 DNS

在 `nslookup`、`ping`、`udp`、`tcp` 和 `httpget` 中使用 `-6` 可以查询 [AAAA 记录](https://www.rfc-editor.org/rfc/rfc3596.html)。即使没有网卡，`localhost` 也能解析为 `::1`。在 Cater 终端中运行以下命令，每次等服务端打印监听地址后再发送数据。

```text
nslookup -6 localhost
echod -6 43127 3 &
netstat -6t
tcp -6 --bench localhost 43127 20577 3
wait
udpechod -6 43127 1 &
udp -6 --info ::1 43127 echo
wait
netstat -6t
```

基准测试会校验 61,731 字节。每条回环连接占用两个槽位。`echod -6 --fork` 为每个客户端创建进程。`muxd -6` 同时提供 TCP 和 UDP 服务，`muxd --dual` 为 IPv4 和 IPv6 分别建立[监听套接字](docs/userspace-and-syscalls.md#ipv6-stream-sockets)。按 `q` 后停止接收新连接，等已有客户端完成传输再退出。

`nslookup [-6] 域名 [服务器地址 [端口]]` 可指定 IPv4 或 IPv6 服务器地址。未指定时，查询 AAAA 优先使用路由通告中的 DNS 服务器，查询 A 优先使用 DHCP 提供的地址。缺少首选配置时使用另一项。若匹配的 UDP 响应带有截断标志，解析器会向同一服务器和端口发起 TCP 重试。

可以用 `httpget -6 http://example.com/` 按域名访问，或用 `httpget http://[2001:db8::7]:8080/docs` 按 [IPv6 地址](https://www.rfc-editor.org/rfc/rfc3986.html#section-3.2.2)访问。请将示例地址换成实际可达的服务器。宿主机运行 `zig build test-ipv6` 可在隔离链路上验证 DNS、HTTP、入站连接、校验和错误、重传和半关闭，无需访问公网。

### TCP 传输

在宿主机的一个终端运行 `zig build tcp-echo`，启动监听 `127.0.0.1:53538` 的并发回显服务。在另一个终端运行 `zig build run` 启动 Cater，然后在虚拟机内用 [`tcp`](user/apps/tcp.zig) 试用管道、文件传输和四连接并发测试。

```sh
echo Cater | tcp 10.0.2.2 53538 -
tcp 10.0.2.2 53538 /etc/motd > /data/motd.txt
cat /data/motd.txt
tcp --bench 10.0.2.2 53538 262147 4
```

前两次传输应分别打印 `Cater` 和保存欢迎信息。用 `-` 表示从标准输入读取。省略输入参数时，`tcp <主机> <端口>` 会立即关闭写入方向，把对端回复原样写入标准输出。连续 10 秒没有就绪的描述符时，命令会报告超时。

`--bench` 的最后两个参数是每条连接的字节数和可选的并发数（1 至 16）。程序从所有连接建立后开始计时，逐字节校验每条连接的回包，收到最后一个 EOF 时结束。结果包含每个方向的总吞吐量、单条连接未确认字节数的峰值和总重传次数。[`netstat -t`](docs/userspace-and-syscalls.md#network-diagnostics) 可查看实时窗口、乱序、往返时间和重传统计。在宿主机按 Ctrl+C 即可停止回显服务。

### TCP 回显服务

用 `zig build run -Decho-port=53536` 启动 QEMU，将宿主机 `127.0.0.1:53536` 的 TCP 连接转发到虚拟机的 2222 端口。交互模式默认关闭端口转发。

在 Cater 中运行 `echod 2222 1`。看到监听提示后，在宿主机的另一个终端运行以下命令。

```sh
python -c "import socket; s = socket.create_connection(('127.0.0.1', 53536)); s.sendall(b'Cater'); s.shutdown(socket.SHUT_WR); print(s.makefile('rb').read()); s.close()"
```

宿主机会输出 `b'Cater'`，Cater 会返回 Shell。[`echod`](docs/vfs-and-drivers.md#tcp-servers) 默认监听 2222 端口。省略连接总数时，服务会持续在前台运行。默认模式用一个进程通过[非阻塞套接字和 `epoll`](docs/userspace-and-syscalls.md#event-descriptors) 同时处理最多 8 个客户端，每个客户端的空闲超时为 30 秒。运行 `echod --fork 2222 1` 可用子进程模式重复上述测试。

### UDP 客户端与服务端

用 `zig build run -Dudp-port=53537` 启动 QEMU。在 Cater 中运行 `udpechod 2223 1`，看到监听提示后，在宿主机的另一个终端发送数据包。

```sh
python -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3); s.sendto(b'Cater', ('127.0.0.1', 53537)); print(s.recv(1472)); s.close()"
```

宿主机会输出 `b'Cater'`，服务端处理一个包后返回 Shell。省略包数即可持续监听。端口转发仅绑定宿主机回环地址，可与 `-Decho-port` 同时使用。

要试用 [UDP 客户端](docs/userspace-and-syscalls.md#ipv4-datagram-sockets)，先在宿主机运行以下命令，启动一个只响应一次的回显服务。

```sh
python -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(('127.0.0.1', 53536)); data, peer = s.recvfrom(1472); s.sendto(data, peer); s.close()"
```

在 Cater 中运行 `udp 10.0.2.2 53536 Cater 2000`。客户端接受 IP 地址或域名、端口、消息和可选的接收超时（毫秒），将回复原样写入标准输出。MTU 为 1500 时，两个命令在 IPv4 上最多可传输 1472 字节，在 IPv6 上最多可传输 1452 字节。`netstat` 可查看已连接的 UDP 对端和丢包数。

要查看[数据包信息](docs/userspace-and-syscalls.md#udp-control-messages)，重新启动上面的一次性回显服务，然后在 Cater 中运行下面两条命令。

```sh
udp --info --ttl 48 --tos 16 10.0.2.2 53536 Cater > /tmp/reply
cat /tmp/reply
```

`--ttl` 和 `--tos` 只作用于这次发送，省略时沿用套接字默认值。收到回复后，`--info` 会把本地地址、端口、接口编号、TTL、服务类型、到达时的 Unix 时间戳和接收队列溢出次数写到标准错误。文件中只保留回复正文。

### 同时提供 TCP 和 UDP 回显

在宿主机上同时打开两个回环端口转发。

```sh
zig build run -Decho-port=53536 -Dudp-port=53537
```

在 Cater 里运行 `muxd`，再用上面的 TCP 和 UDP 客户端分别测试。服务默认监听 TCP 2222 和 UDP 2223，最多同时处理 8 条 TCP 连接。每条连接单独保留尚未发完的数据，慢速客户端不会阻塞其他连接。

在 Cater 里按 `q` 或关闭输入管道即可停止接收新连接。已有连接可以继续收发，空闲 30 秒后超时。退出时会显示连接数、数据报数量和[等待统计](docs/userspace-and-syscalls.md#descriptor-flags-and-readiness)。可用 `muxd TCP端口 UDP端口` 指定其他虚拟机端口，内置的 QEMU 转发目标固定为 2222 和 2223。

## 文件和管道传输

在交互式 shell 中运行下面的命令。第一行会输出一次 `Cater`，同时生成两个内容相同的文件。第三行只向第二个文件追加一行。

```sh
echo Cater | tee /tmp/original | cat | tee /tmp/mirror | cat
cmp /tmp/original /tmp/mirror
echo saved | tee -a /tmp/mirror
pfiles -v | cat
musl-test --transfer-vectors
dynamic-test --transfer-tcp
```

[`tee`](user/apps/tee.zig) 将输入同时写到标准输出和最多 32 个文件。`-a` 表示追加，`-i` 忽略 SIGINT，路径以短横线开头时可以在前面加 `--`。某个文件写入失败时，其余输出仍会继续。多个进程同时读取同一条管道时，`tee` 用私有管道保证写入文件和标准输出的内容一致。清空目标文件前也会检查它是否与输入文件相同。[`cat`](user/apps/cat.zig) 用 `-` 表示标准输入，在支持的管道上使用 `splice`。[`cp`](user/apps/cp.zig) 使用 `copy_file_range`，读取动态生成的文件时可以回到缓冲读写。

一条管道最多串联八个命令，整组共用一个作业号，输出重定向只作用于最后一个命令。`pfiles -v` 可以查看管道两端的排队字节数和容量。[传输系统调用](docs/userspace-and-syscalls.md#file-and-pipe-transfers) 使用内核缓冲区，每次最多传输 4096 字节，调用方需要处理短读写。

## 文件建议锁

多个命令要协作修改同一份数据时，可以约定使用同一个锁文件。在虚拟机里先启动写入方和读取方，趁写入方还没退出时查看谁在等待。

```sh
flock -F /tmp/holder busybox sleep 8 &
flock -s /tmp/holder echo ready &
lslocks
lslocks -b
cat /proc/locks
wait
```

写入方持有独占锁，释放后读取方才会打印 `ready`。[`lslocks`](user/apps/lslocks.zig) 用相同的 ID 标记等待项 `WAIT` 与第一个冲突的持锁项 `HELD`。`-b` 只显示等待项，`-p pid` 和 `-i inode` 可以过滤，`-n` 隐藏表头。打开文件描述（OFD）上的区间锁显示 PID `-1`。[锁快照](docs/vfs-and-drivers.md#advisory-locks) 仅对本次启动有效。

[`flock`](user/apps/flock.zig) 默认等待。`-n` 立即尝试，`-w 250ms` 设置最长等待时间，`-E 75` 指定冲突退出码。`-F` 让命令替换启动器。使用 `-o` 时，命令执行后只由等待它的父进程保留锁。单独传入数字可以操作继承的描述符，例如 `flock -u 3` 释放描述符 3 的整文件锁。

```sh
flock -w 250ms -E 75 /tmp/holder -c 'echo saved >> /tmp/log'
flock --start 16 --length 8 /tmp/index lslocks
musl-test --locks-wait
dynamic-test --locks-race
```

`--fcntl`、`--start` 或 `--length` 会启用 OFD 字节区间锁，长度为零时也覆盖将来追加的内容。[进程区间锁和 OFD 区间锁](docs/userspace-and-syscalls.md#advisory-locks) 会相互冲突，`flock` 整文件锁独立判定。三种锁都依赖程序主动配合，未申请锁的程序仍可读写。

## 系统日志

先看启动记录，再写一条应用日志。最后一条命令只跟踪新出现的警告及更严重的消息，空闲十秒后退出。

```sh
dmesg -k --count 10
logger -k -p local0.warn -t worker queue full
dmesg -u -f local0 -l warn+
dmesg -W -l warn+ --timeout 10s
```

[`dmesg`](user/apps/dmesg.zig) 默认从上次清除的位置开始读。`--all` 从最早保留的记录读起，`-w` 回放后继续等待，`-W` 只看新记录。`-t` 隐藏时间戳，`-r` 显示数字优先级，`--stats` 查看容量和共享读取位置剩余的字节数。`-C` 设置清除标记，`-c` 先读出快照再设置标记。`-D`、`-E` 和 `-n 1` 到 `-n 8` 控制内核控制台输出。应用写入的消息不会直接打印到控制台。

可以把前台[日志服务](user/apps/syslogd.zig)作为 shell 后台任务启动。看到 `listening /dev/log` 后再发送消息。以下示例接收两条消息后释放套接字。空闲超时的退出码为 124。

```sh
syslogd -v -O /data/messages -s 64 -b 2 --count 2 --timeout 30s &
logger -p daemon.notice -t backup starting
busybox logger -t backup finished
wait
tail -n 2 /data/messages
```

默认文件为 `/tmp/messages`。`-s` 以 KiB 指定轮转大小，`-b 2` 保留 `.0` 和 `.1` 两个归档，`.0` 最新。`-b 0` 原地截断，`-s 0` 关闭轮转。单条消息超过上限时会完整写入空文件。外部改名后，`SIGHUP` 会让服务重新打开文件，`SIGINT` 和 `SIGTERM` 会让服务退出。`-O -` 输出到标准输出，`-K` 转发到 `/dev/kmsg`。`-l warn` 接受警告及更严重的消息。每条记录都带有内核提供的发送进程和用户、组编号。

[`logger`](user/apps/logger.zig) 没有消息参数时会逐行读取标准输入，`-s` 同时输出到标准错误。单条消息的 960 字节上限包含优先级前缀和标签。两个命令都可以用 `-u 路径` 选择内存文件系统里的其他本地套接字。内置的 BusyBox 接收端需要显式使用 `busybox syslogd -n -L -O /tmp/busy.log` 才能把应用日志写入本地文件。它退出时可能留下 `/dev/log`。用 `netstat -x` 确认原服务已停止后，可用 `busybox rm /dev/log` 删除残留项。

[内核日志接口](docs/userspace-and-syscalls.md#system-logs) 保留最近 256 条记录，落后的读者会收到丢失提示。重启后只保留已写入数据盘的文件。

## 文件通知和日志跟随

在虚拟机中监听一个目录。看到 `watch 1 /tmp/changes` 后再创建文件。重命名前后的两条事件会带相同的非零编号，监听程序收到四条记录后自动退出。

```sh
mkdir /tmp/changes
inotify -v -n 4 -t 30s -e create,move,delete /tmp/changes &
echo first > /tmp/changes/a
mv /tmp/changes/a /tmp/changes/b
rm /tmp/changes/b
wait
```

[`inotify`](user/apps/inotify.zig) 依次打印监听编号、事件类型、配对编号和路径，并转义不可打印字符及反斜杠。多次使用 `-e` 可以组合过滤条件。`-x` 排除已经从目录删除的文件的后续活动。空闲超时返回 124。队列溢出时程序返回 1，需要重新扫描目录。`pfiles -v PID` 可以查看排队字节数和监听数量。也可以用 `busybox inotifyd - /tmp/changes:ndx` 监听目录。

```sh
tail -n 5 /etc/motd
echo example | tail -c 4
tail -n +2 /proc/meminfo
timeout 30s tail -F -n0 /tmp/changes/log &
echo one > /tmp/changes/log
mv /tmp/changes/log /tmp/changes/old
echo two > /tmp/changes/log
wait
```

[`tail`](user/apps/tail.zig) 默认显示最后十行。数字前加 `+` 可以指定起始行或字节，从 1 开始计数。`-q` 和 `-v` 控制多文件输出的标题。跟随单个普通文件时，`-f` 在文件改名后继续读取原文件，`-F` 按路径重试，在同名文件重建后从头读取。检测到文件缩小时会从头读取。如果两次检查之间发生截断且数据迅速写过原偏移，可能漏掉开头的数据。

[文件监听](docs/userspace-and-syscalls.md#file-notifications) 支持内存文件系统、FAT32 和启动归档中的文件与目录直接子项。可以运行 `musl-test --notify-moves` 和 `dynamic-test --notify-race` 验证。监听队列不会跨重启保留。

## 保存文件

首次运行 `zig build run` 时，启动器会在项目根目录创建 `cater-data.img`。在 Shell 中运行以下命令。

```sh
mkdir "/data/Project Notes"
cd "/data/Project Notes"
mkdir archive
echo hello > "archive/My report.txt"
echo Cater >> "archive/My report.txt"
poweroff
```

再次运行 `zig build run`。前三条命令会列出保存的文件并读回两行内容。后面的命令用于删除示例文件和空目录。

```sh
cd "/data/Project Notes"
ls archive
cat "archive/My report.txt"
rm "archive/My report.txt"
rmdir archive
cd /data
rmdir "Project Notes"
```

路径中有空格时，用单引号或双引号括起来。文件名和目录名各自最多占 128 个 UTF-8 字节，支持中文，英文字母匹配时忽略大小写。目录空间会按需扩展。

M13 数据盘可直接使用，无需格式化。建议先关机并备份 `cater-data.img`。写入子目录或长文件名后，M13 内核将无法挂载该数据盘。自动测试使用临时数据盘，启动镜像保持只读。

### 离线检查数据盘

先关闭虚拟机，停止其他可能写入镜像的程序。然后在宿主机项目根目录中运行以下命令。默认检查 `cater-data.img`。工具支持未分区的 Cater 数据盘，GPT/UEFI 启动镜像使用另一种布局。

```sh
zig build fatcheck
zig build fatcheck -- --json cater-data.img
```

`zig build` 还会生成 `zig-out/bin/fatcheck`（Windows 下为 `fatcheck.exe`）。脚本中请直接运行这个程序以获取准确的退出码。Zig 构建器会把所有非零退出码视为构建步骤失败。

| 退出码 | 检查结果 | 处理建议 |
| --- | --- | --- |
| 0 | `clean` | 已通过支持范围内的元数据检查。 |
| 1 | `rollback` 或 `replay` | 先备份。用支持日志恢复的 Cater 内核挂载副本，关机后再检查副本。 |
| 2 | `corrupt` | 保留原件，在副本中排查报告标明的扇区、目录槽位或簇。 |
| 3 | 参数或宿主机错误 | 检查路径、文件大小、访问权限以及是否有其他程序正在写入。 |

[离线工具](docs/vfs-and-drivers.md#offline-integrity-checks)只读检查，不会修复或改写镜像。前后两次读取的 SHA-256 一致，表明两次读取的镜像内容相同。没有原始文件校验值时，工具无法判断普通文件的每个字节是否符合预期。

### 移动文件和原地编辑

在 Cater 中创建一个文件，重命名后覆盖开头的五个字节。

```sh
cd /data
echo hello > draft.txt
mv -n draft.txt "Final note.txt"
mmap "Final note.txt" 0 Cater
sync "Final note.txt"
mmap "Final note.txt"
```

最后一条命令会输出 `Cater`。输入 `poweroff` 关机，用 `zig build run` 重新启动后，运行 `cat "/data/Final note.txt"` 可以再次读到修改后的内容。重复试验时请换一个新文件名。`mv -n` 会拒绝覆盖已有目标，普通 `mv` 可以替换已关闭的文件。两个路径需要在同一可写挂载点内，可以都在 `/data` 或都在 `/tmp`。目标路径要包含文件名。移动上级目录后，Shell 提示符和 `pwd` 会显示更新后的路径。

`mmap 文件` 显示文件快照。`mmap 文件 字节偏移 文本` 在原有大小内改写文件并等待 `msync` 完成，偏移从零开始。`sync 路径` 刷新指定文件或目录。[恢复日志](docs/vfs-and-drivers.md#write-ordering-and-failures)保护单次元数据操作和每批最多 4096 字节的写入。较大的写入如果中途停止，可能只保留已提交的部分。要完整替换文件，可以先写临时文件，执行 `sync` 后再用 `mv` 替换目标。

### 文件时间戳

```sh
touch -d 2000-02-29T00:00:01.123456789Z /tmp/example
stat /tmp/example
cp -p /tmp/example /data/example
stat -c '%n %X %Y %W' /tmp/example /data/example
date -r /data/example -I
ls -l /data
```

[`touch`](user/apps/touch.zig) 同时更新访问和修改时间。用 `-a` 或 `-m` 只改其中一项，`-r 文件` 复制参考文件的时间，`-c` 跳过不存在的目标。[`stat`](user/apps/stat.zig) 以 UTC 显示时间，`%X`、`%Y`、`%Z` 和 `%W` 分别输出访问、修改、元数据变更和创建的 Unix 秒数。没有创建时间时显示 `-` 或零秒。`stat -L` 跟随末尾链接。`ls -lu` 与 `ls -lc` 分别显示访问和变更时间。`date -r 文件` 可以格式化最后修改时间。

`/tmp` 保留纳秒字段。[FAT32](docs/vfs-and-drivers.md#file-times) 以 UTC 保存访问日期、精确到两秒的修改时间和精确到百分之一秒的创建时间。示例中 `/data` 的修改时间读回为 `00:00:00`。挂载期间单独记录元数据变更时间，重新挂载时从修改时间恢复。

### 调整文件大小和查看按需分页

请在数据盘上使用新文件名。下面的命令创建一个 12345 字节的文件，修改第三页的内容，再把文件缩小并重新扩展。

```sh
cd /data
truncate -s 12345 "test file"
mmap --probe "test file" 9000
mmap "test file" 9000 Cater
mmap --probe "test file" 9000
truncate -s 8999 "test file"
truncate -s 12345 "test file"
mmap --probe "test file" 9000
rm "test file"
```

三次读取的结果依次为 `0x00`、`0x43`（字母 `C`）和 `0x00`。每次探测都新建一个共享映射。`pages=4 resident=0->1` 表示映射覆盖四页，访问一个字节后建立了一页映射。这个数字只统计当前进程的视图，其他进程可以共享底层数据。

`truncate -s 字节数 文件名` 可以在 `/data` 或 `/tmp` 创建文件或调整已有文件的长度。缩小时会丢弃超出新长度的内容，扩展时新增区域用零填充。[共享映射](docs/userspace-and-syscalls.md#changing-the-file-size)和 `mmap --probe` 目前只支持 `/data`。如果访问的整页都位于文件末尾之后，访问进程会因 `SIGBUS` 终止。

### 复制和比较目录树

在虚拟机中运行以下命令，首次运行时请使用尚未创建的目标目录。最后一条命令会输出 `/data/backup/sub/note.txt`。重启后备份仍然存在。

```sh
mkdir /tmp/notes
mkdir /tmp/notes/sub
echo hello > /tmp/notes/sub/note.txt
cp -r /tmp/notes /data/backup
cmp /tmp/notes/sub/note.txt /data/backup/sub/note.txt
find /data/backup -name note.txt
```

- `cp [-rnp] 源路径 目标路径` 支持跨挂载点复制二进制文件。`-r` 递归复制目录，`-n` 拒绝覆盖同名文件。`-p` 或 `--preserve=timestamps` 按目标文件系统的精度保留文件和目录的访问时间与修改时间。目标目录已存在时，副本会放在该目录里并沿用源名称。不能把目录复制到它自身或其子目录中。
- `cmp 文件1 文件2` 在内容相同时保持静默。内容不同时，会报告第一个不同的字节位置（从 1 开始）或较短文件的长度。返回码 0 表示相同，1 表示有差异，2 表示出错。
- `find [路径] [-name 文件名]` 默认从当前目录开始，按名称精确匹配，区分大小写。[遍历器](user/lib/directory.zig)最多支持 24 层目录（含起始目录），同时受可用文件描述符数量限制。

`cp` 按文件逐个写入目标目录中的临时文件，同步并关闭后再改名。递归复制中途失败时，已复制的文件和已建目录会保留。进程意外退出或掉电也可能留下临时文件。复制范围为文件内容和目录结构。

## 架构与工程文档

- [AGENTS.md](AGENTS.md) — 贡献者与 AI 协作工程手册
- [docs/architecture.md](docs/architecture.md) — 内核分层架构
- [docs/boot-and-hal.md](docs/boot-and-hal.md) — Limine 引导隔离、`BootInfo` 契约与多架构移植指南
- [docs/memory-management.md](docs/memory-management.md) — HHDM、Buddy PMM、Slab 内核堆与 VMAR/VMO 设计
- [docs/concurrency-and-smp.md](docs/concurrency-and-smp.md) — Per-CPU 状态、7 级锁层级与 SMP 调度器设计
- [docs/object-and-ipc.md](docs/object-and-ipc.md) — 统一引用计数对象、能力句柄表与 Channel IPC 设计
- [docs/userspace-and-syscalls.md](docs/userspace-and-syscalls.md) — U-Mode 隔离、CoW/`SUM=0` `usercopy`、ELF64 加载与两套系统调用表
- [docs/vfs-and-drivers.md](docs/vfs-and-drivers.md) — VFS（`FileObject`、`tarfs`/`ramfs`/`devfs`/`fatfs`/`pipe`）、Initrd 与中断分发
- [docs/coding-style-and-git.md](docs/coding-style-and-git.md) — Zig 代码规范、注释原则与 Git 分支工作流

## 许可证

本项目采用 [MIT License](LICENSE) 开源许可。
