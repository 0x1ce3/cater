# Local state in `.cater/`

Cater keeps host files that should survive a rebuild under `.cater/` at
the repository root. Git ignores the entire directory. A fresh checkout
can start without it. Create each directory only when its contents are
needed. Keep local state out of source packages and preserve it during
cache cleanup.

## Where files belong

| Path relative to the repository root | Contents | Created by |
| --- | --- | --- |
| `.cater/disks/<family>.img` | Writable guest data mounted at `/data` | Interactive QEMU launcher |
| `.cater/logs/<arch>-<nonce>.log` | One optional interactive QEMU serial transcript | Interactive QEMU launcher |
| `.cater/boards/<vendor_model>/` | Firmware, a known working image and supporting evidence for one board | Board operator |
| `boards/<vendor_model>/` | Tracked board guide, packaging code and tests | Board maintainer |
| `zig-out/boards/<vendor_model>/` | Rebuildable candidate images | Build and packaging tools |

Keep compiler caches in `.zig-cache/`. Use temporary storage for downloads,
extracted distribution images and disposable test data. When adding a new
kind of local state, document its path, writer and retention rules here.

## Persistent data disks

The default interactive boot uses `.cater/disks/fat32.img`. The value of
`-Ddata-fs` selects the filename stem. Supported names are `fat12`, `fat16`,
`fat32`, `exfat`, `ext2`, `ext3` and `ext4`. All architectures share the
same volume for a given family. Test boots use separate scratch disks.

The [disk resolver](../../tools/disk/paths.zig) checks two paths per family.

| Files present | Interactive launch |
| --- | --- |
| Neither | Create `.cater/disks/<family>.img` |
| Only the file under `.cater/disks/` | Verify and reuse it |
| Only `cater-<family>.img` at the repository root | Verify and reuse it in place |
| Both | Stop before writing either file |

The selected file must be a regular file. The resolver rejects a symbolic
link at the disk filename. Stop all writers before copying or inspecting
a disk. To resolve a conflict, back up both files and leave the chosen
volume at just one of the two paths. See the [storage guide](../guides/storage.md)
for offline checks and exports.

## QEMU serial logs

Use `zig build run -j1 -Dserial-log=true` to record a session. The
[launcher](../../tools/qemu/runner.zig) uses the target architecture
(`riscv64`, `aarch64` or `x86_64`) and a random hexadecimal suffix.
It creates the file exclusively and prints its path. Logging is off by
default. Review transcripts for echoed commands and private data before
sharing them.

## Physical board records

Match the directory name to the [board package](../../boards/README.md),
for example `.cater/boards/milkv_duo_s/`. Use the following paths within it.

| Path | Retention and updates |
| --- | --- |
| `firmware/` | Keep original inputs under their vendor filenames. Preserve them across builds. |
| `verified/` | Replace the last working image only after a successful physical cold boot of its replacement. |
| `logs/YYYY-MM-DD/` | Group boot transcripts, command output, device trees and optional compressed captures by test date. Use distinct names for repeated runs. |
| `SHA256SUMS` | Record SHA-256 digests with paths relative to the board directory. Refresh affected entries when retained files change. |
| `README.md` | Optional local inventory with firmware provenance, release details and the date and result of verification. |

For example, `firmware/boot.sd` is the original Milk-V Duo S input.
Build the candidate at `zig-out/boards/milkv_duo_s/boot.sd`. After the
[cold boot check](../../boards/milkv_duo_s/README.md#hardware-verification),
copy the tested candidate to `verified/boot.sd` and update its checksum.

## Cleanup and backup

Back up irreplaceable disks, firmware and test evidence separately.
Git cannot restore ignored files. Keep automatic cleanup outside
`.cater/`. Review old logs manually before removing them and update the
board checksum list if a recorded capture is removed.
