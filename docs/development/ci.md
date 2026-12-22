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
| Full acceptance | Both host platforms and all twelve guest configurations |

The selector compares the previous push tip with the new tip, or the PR base
with GitHub's test merge. It treats a move as a deletion and an addition.
The repository check validates incoming commits and omits the synthetic PR
merge. The stable **CI result** job checks that all selected jobs succeeded.
Use it for branch protection.

## Guest regression

The [QEMU workflow](../../.github/workflows/qemu.yml) runs at most two
groups concurrently on separate machines. Within a group the steps reuse
build outputs and run sequentially to avoid device and port conflicts.

| Group | Configurations |
| --- | --- |
| Base | Normal, safe, PCI, multicast and IPv6 |
| Hardware | PCI assignment, APLIC, MSI-X, IMSIC assignment, INTx fallback and MMIO and PCI multi-link fixtures |

The ordinary integration path runs only the normal step in the base group.
Each group has a 35-minute timeout. The guest watchdog still applies to
each boot. Failed guest commands retain their serial log for seven days.
A newer PR run cancels its predecessor. Pushes to `main` stay independent.
Actions use read-only repository access and pinned revisions. The Zig setup
action supplies the compiler and cache.

## Measuring cost

Measure elapsed time from run start to finish. Sum each job's duration
separately to measure runner occupancy. Compare runs with the same scope.

The [M68 baseline](https://github.com/0x1ce3/cater/actions/runs/51019557303)
took 18 min 27 s elapsed and 22 min 35 s across all jobs. The QEMU job took
18 min 21 s, including a redundant 64 s formatting step. A normal integration
run now selects one guest command out of twelve. Actual hosted timings depend
on cache state and runner speed.

To reproduce a failure, open the first failing step and download its serial
log. Run the same command from the [test guide](testing.md) locally.
