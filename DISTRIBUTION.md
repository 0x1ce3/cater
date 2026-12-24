# Distributing Cater builds

Cater's own source files remain under the [MIT license](LICENSE).
Copyright and license notices in dependencies remain in force. Choose
the kernel profile before publishing a release. The default and lean
builds should use separate, fresh installation prefixes.

## Default build

The kernel, `extcheck` and the QEMU launcher link the pinned
[lwext4](https://github.com/gkostka/lwext4/tree/b2d8fe025940cf4091fc40334aedd64d56034cdc)
implementation directly. Its [license notes](https://github.com/gkostka/lwext4/blob/b2d8fe025940cf4091fc40334aedd64d56034cdc/README.md#license)
identify `ext4_extent.c` and `ext4_xattr.c` as GPL components. Both files
allow GPL version 2 or later. Cater selects [GPL version 2](https://www.gnu.org/licenses/old-licenses/gpl-2.0.en.html)
for distribution of each combined executable containing those modules.
This includes a kernel built for a FAT data disk. The full license text
is installed as `share/cater/ext4/lwext4/LICENSE`.

The default kernel also links the read-only importer built from
[NTFS-3G](https://github.com/pbatard/ntfs-3g/tree/d2901a3d5da0bbc8f993e42a7c249e2b46decd8c).
The combined kernel uses the same GPL version 2 distribution terms.
The package includes the original source, COPYING, COPYING.LIB and
per-file notices under `share/cater/ext4/ntfs3g/`. Both kernel profiles
include [lib9660](https://github.com/erincandescent/lib9660/tree/17704f87e833f3de46b1546864d47ef4a6d12b97).
Preserve the copyright and permission notice from `lib9660/COPYING`.

For each default release, distribute the corresponding complete source
alongside the binaries. For downloads, put both archives on the same
release page with equivalent access. The GPL covers the combined kernel,
including the Zig glue, interface definitions, linked code and scripts
controlling compilation and installation. Preserve the license texts,
attributions, disclaimers and recipients' rights to modify and redistribute.
Mark any changes to upstream files and their dates. Do not apply additional
restrictions to the covered executable.

From a clean checkout of the exact release revision, use Zig 0.17.1
and repeat the same architecture, optimization and other build options
for both commands. For example, on a RISC-V release run

```sh
zig build -j1 -Darch=riscv64 -Doptimize=safe -p release/full
zig build sources -j1 -Darch=riscv64 -Doptimize=safe -p release/full
```

Archive both `source/` and `share/cater/ext4/` from that prefix. Include
the release commit ID, all configuration overrides and any additional
patches or scripts you used. The latter directory holds the build example,
the unmodified C sources and their original per-file notices. The source
tree includes the build modules, public ABI, kernel, userspace, tools,
`kernel/boot/kernel.ld`, Limine menu and `config/rootfs/`. The package
manifest pins the dependencies. `BUILD.txt` identifies the source package
version, compiler, target, optimization and library profile. Local disks,
serial logs and generated images stay outside `source/`. Build from `source/` with the listed
command. Zig fetches the pinned packages. Verify a fresh build and check
that the release contains sources for every linked module before uploading.
A branch URL can change and cannot identify a release on its own.

## Lean build

```sh
zig build -j1 -Dext4=false -p release/lean
zig build sources -j1 -Dext4=false -p release/lean
```

This profile excludes NTFS-3G and the two GPL lwext4 implementation
files from the compiler inputs and installed library sources. It supports compatible ext2 and
ext3 volumes. It rejects extents and cannot format ext4. Distribute its
notices in `share/cater/lean/` with the binaries. lwext4's top-level GPL
text remains there for reference. Individual permissive notices govern
the compiled subset. Keep the original copyright, license and disclaimer
for every file, including the special attribution for the derivative of
the RSA Data Security, Inc. MD4 Message-Digest Algorithm in `ext4_hash.c`.
Both builds use libfdt under BSD-2-Clause and retain Flanterm's license.

## FatFs in both builds

The kernel, image builder, FAT checker and QEMU launcher use
[FatFs R0.16](https://github.com/zephyrproject-rtos/fatfs/tree/4f60a12c58c3de4246857ad87c40239ecd93349b).
Both profiles install `ff.c`, `option/ffunicode.c` and the original headers
in the profile's `fatfs/` directory. Preserve ChaN's copyright, condition
and disclaimer when redistributing these sources. Cater's configuration
and private bridge are in the matching source tree.

## Boot images and separate programs

The source step covers Cater code for both host and guest. A boot disk,
initrd or entire installation prefix also contains independently supplied
software. The repository pins **binary** fixtures for Limine, BusyBox,
musl, glibc and other runtime files. Before shipping such an image,
inventory those exact files, collect their applicable notices, preferred
sources, configuration and build scripts, and satisfy each component's
redistribution terms separately. In particular, provide matching BusyBox
source and honor the LGPL terms of the supplied GNU libraries. The fixture
archives alone do not provide this material. The kernel's combined-work
terms do not automatically apply to separate applications using system calls.
