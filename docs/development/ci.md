# Continuous integration

[CI](../../.github/workflows/ci.yml) runs for pull requests targeting
`main` and pushes to `main`. Select **Run workflow** on the
[Actions page](https://github.com/0x1ce3/cater/actions/workflows/ci.yml)
for a complete regression. A merge with a separate `CI: full` line in its
message selects the same checks.

| Selection | Checks |
| --- | --- |
| Documentation, Markdown and license only | Links, fragments, commit messages and script tests |
| Maintenance scripts, layer scanner or cache cleaner only | Repository checks and Ubuntu and Windows host tests |
| Other changes, including unknown paths | Host checks, formatting on Ubuntu and the normal two-boot test |
| Full acceptance | Both host platforms, all three target ABIs and all 64 guest configurations |

The selector compares the previous push tip with the new tip, or the PR base
with GitHub's test merge. It treats a move as a deletion and an addition.
The repository check validates incoming commits and omits the synthetic PR
merge. The stable **CI result** job checks that all selected jobs succeeded.
Use it for branch protection.

Before building, host and guest jobs [fetch pinned packages](../../scripts/fetch_dependencies.py)
with `zig build --fetch=needed`. A Git transport failure during discovery
or unpacking can trigger up to three retries after 5, 15 and 40 seconds.
Hash mismatches, other diagnostics, compilation errors and test failures
stop their step immediately.

## Guest regression

The [QEMU workflow](../../.github/workflows/qemu.yml) runs at most two
groups concurrently on separate machines. Full runs cover 23 RISC-V, 21 AArch64 and
20 x86-64 configurations. Within a group the steps reuse
build outputs and run sequentially to avoid device and port conflicts.

| Group | Configurations |
| --- | --- |
| Base | Normal, supervised services, FAT12, FAT16, FAT32, exFAT, ext2, ext3, ext4, lean ext2, ISO 9660, NTFS, safe, multicast and IPv6 on each target. A separate run switches `virt` to PCI and Q35 to PCI without MSI-X. |
| Hardware | PCI assignment, mixed MSI-X and multi-link PCI with and without MSI-X on all targets. Both `virt` guests also exercise multi-link MMIO. RISC-V adds direct APLIC and IMSIC assignment. |

The ordinary integration path checks the [three installed images](../../scripts/check_images.py)
and runs the two-boot self-test in the base group. Every base group compares
the EFI payloads against their installed kernels, menus and archives. The
default kernel must omit the self-test entry point. Only the two validation
archives may contain the four test executables and two test libraries.
The service fixture boots the production archive and checks PID 1, the
release file, GNU and musl programs and the absence of test programs.
CI uses the default VirtIO entropy device for GNU startup.
Each group has a 35-minute timeout. The guest watchdog still applies to
each boot. Full self-tests allow 240 seconds per boot. Focused interactive
fixtures allow 120 seconds. Full base jobs run `e2fsck -fn` on
each ext family image after its two boots. RISC-V imports 4 KiB images.
x86-64 imports 1 KiB ext3 and ext4 images. AArch64 uses the Cater
formatter. FAT fixtures import Linux images on RISC-V and create fresh FatFs
images on Arm and x86. They check raw exports with dosfstools or exfatprogs.
All three guests copy files from read-only images generated with
genisoimage and ntfs-3g. The launcher checks their hashes before and
after each run. Both hosts exercise the lean build and verify the source sets. Failed guest commands retain their serial log for seven days.
The base job also [checks the captured output](../../scripts/platform_matrix.py)
for both ordered suite sequences, resource records and the offline recovery
reports. Full runs also check service readiness, failed dependencies,
configuration changes and restart limits across two normal boots. The
`platform-<arch>` artifact keeps `qemu.log`, `boots.json`, `services.log`,
`services.json` and package versions for seven days. Use the
[local comparison](testing.md#comparing-installations) for two releases
and the firmware swap.
To review a local run, redirect both streams to one file. For example,
`zig build test-qemu -Darch=x86_64 -j1 > qemu.log 2>&1` captures both boots
and the offline FAT checks. Look for the first and second boot completion
markers and the clean journal report.
A newer PR run cancels its predecessor. Pushes to `main` stay independent.
Actions use read-only repository access and pinned revisions. The Zig setup
action supplies the compiler and cache.

## Measuring cost

Measure elapsed time from run start to finish. Sum each job's duration
separately to measure runner occupancy. Compare runs with the same scope.

The [M68 baseline](https://github.com/0x1ce3/cater/actions/runs/51019557303)
took 18 min 27 s elapsed and 22 min 35 s across all jobs. The QEMU job took
18 min 21 s, including a redundant 64 s formatting step. A normal integration
run now selects one default RISC-V guest command. Actual hosted timings depend
on cache state and runner speed.

To reproduce a failure, open the first failing step and download its serial
log. Run the same command from the [test guide](testing.md) locally.
