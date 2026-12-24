# Files and persistent storage

## Temporary files

Use `/tmp` for working files, including Unix socket paths. Both profiles
create a new ext2 volume in RAM on each boot. Its 64 MiB capacity and
4096 inodes include filesystem metadata and reserved inodes. Storage
is allocated on demand. Free RAM can run out first. A long sparse file
does not reserve the intervening bytes. To keep data across a restart,
copy it to `/data` before shutting down.

```sh
echo hello > /tmp/note
ln /tmp/note /tmp/alias
rm /tmp/note
cat /tmp/alias
cp /tmp/alias /data/note
```

## Saving files

On a fresh checkout, `zig build run` creates `.cater/disks/fat32.img`.
All architectures use the same disk for a given family. If the older
`cater-<family>.img` exists in the project root, the launcher reuses it
in place. If both paths exist, startup stops before writing either disk.
After shutdown, back up both files and leave only the intended volume at
one of those two paths. The offline FAT checker applies the same rule
when called without a path.

The earlier `cater-data.img` is a separate format. Cater never selects,
moves, converts or removes it automatically. Keep any copies of that disk
outside the family paths. The cache cleaner leaves all persistent data alone.

Try these commands in the shell.

```sh
mkdir "/data/Project Notes"
cd "/data/Project Notes"
mkdir archive
echo hello > "archive/My report.txt"
echo Cater >> "archive/My report.txt"
poweroff
```

Run `zig build run` again. The first three commands below list the saved file and print both lines. The remaining commands remove the example file and its empty directories.

```sh
cd "/data/Project Notes"
ls archive
cat "archive/My report.txt"
rm "archive/My report.txt"
rmdir archive
cd /data
rmdir "Project Notes"
```

Use single or double quotes around paths containing spaces. Each component
can contain up to 128 UTF-8 bytes. Close a file before removing it or
replacing it with another one.

### Choosing a FAT disk

Select a format on the host. For example, `zig build run -j1 -Ddata-fs=exfat`
boots with `.cater/disks/exfat.img`. Each format keeps its own files and service
configuration. Shut down QEMU before changing the image or booting another
guest that uses it.

| Option | Data file | Formatted capacity | Directory names |
| --- | --- | ---: | --- |
| `fat12` | `.cater/disks/fat12.img` | 1.40625 MiB | Long names and short aliases, fixed root |
| `fat16` | `.cater/disks/fat16.img` | 16 MiB | Long names and short aliases, fixed root |
| `fat32` | `.cater/disks/fat32.img` | 62.5 MiB | Long names and short aliases, growing root |
| `exfat` | `.cater/disks/exfat.img` | 64 MiB | Unicode names, growing root |

New images include 9232 additional sectors for recovery. For Unix permission
bits and links, [choose an ext disk](#using-ext2). Automated tests use private
disks and keep the boot image read-only.

### Checking a data disk

Shut down the guest and stop other writers first. Run on the host from the project root. The default input is `.cater/disks/fat32.img`. The checker accepts unpartitioned FAT data disks. The GPT/UEFI boot image has a different layout.

```sh
zig build fatcheck
zig build fatcheck -- --json .cater/disks/fat32.img
```

`zig build` also installs `zig-out/bin/fatcheck` (`fatcheck.exe` on Windows). Run the executable directly to preserve its exit code in scripts. The Zig build runner treats any nonzero exit as a failed step.

| Exit | Result | Next action |
| --- | --- | --- |
| 0 | `clean` | The supported metadata checks passed. |
| 1 | `replay` | Save a backup. Let a journal-aware Cater kernel mount a copy, shut down and check that copy again. |
| 2 | `corrupt` | Preserve the original. Inspect the reported sector, directory slot or cluster on a copy. |
| 3 | Usage or host error | Check the path, file size, permissions and whether a writer is active. |

The [offline checker](../subsystems/filesystem.md#offline-integrity-checks) never repairs the image. It checks the file's SHA-256 before and after inspection. This confirms that the two reads agree. It cannot tell whether arbitrary file contents match their intended values.

### Importing and exporting FAT images

Use fresh destination names and keep the original. `--create` formats a
blank image. `--protect` copies a clean external image into a new one with
recovery space. `--export` produces an ordinary raw volume, including
any verified pending writes. For example, on the host run

```sh
zig build fatcheck -j1 -- --create fat16 blank.img
zig build fatcheck -j1 -- --protect existing-exfat.img .cater/disks/exfat.img
zig build run -j1 -Ddata-fs=exfat
# After poweroff
zig build fatcheck -j1 -- --json .cater/disks/exfat.img
zig build fatcheck -j1 -- --export .cater/disks/exfat.img exchange.img
fsck.exfat -n exchange.img
```

For FAT12, FAT16 and FAT32, use `fsck.fat -n` on the export. Input volumes
must use 512-byte sectors. The protected area starts on a 4 KiB boundary.
See [supported layouts](../subsystems/filesystem.md#supported-volume)
before importing an image.

### Moving and editing files

In Cater, create a file on the data disk, move it to a new name and overwrite the first five bytes.

```sh
cd /data
echo hello > draft.txt
mv -n draft.txt "Final note.txt"
mmap "Final note.txt" 0 Cater
sync "Final note.txt"
mmap "Final note.txt"
```

The final command prints `Cater`. After `poweroff` and another `zig build run`, try `cat "/data/Final note.txt"`. Use a fresh name for another run. `mv -n` refuses an existing destination. Plain `mv` can replace a closed file. Both paths must belong to the same writable mount, either `/data` or `/tmp`. Moving an ancestor updates the shell prompt and `pwd`. Give the exact destination path, including the filename.

`mmap file` prints a snapshot. `mmap file byte-offset text` writes within the existing size and waits for `msync`. Offsets count bytes from zero. `sync path` flushes that file or directory. The [recovery log](../subsystems/filesystem.md#write-ordering-and-failures) protects individual metadata operations and writes of up to 4096 bytes per transaction. A larger update can leave a completed prefix. Use a temporary file, sync it and rename it to publish a complete replacement.

### File timestamps

```sh
touch -d 2000-02-29T00:00:01.123456789Z /tmp/example
stat /tmp/example
cp -p /tmp/example /data/example
stat -c '%n %X %Y %W' /tmp/example /data/example
date -r /data/example -I
ls -l /data
```

[`touch`](../../userspace/apps/files/touch.zig) sets the access and modification times. Use `-a` or `-m` to change only one field, `-r FILE` to copy a reference pair and `-c` to skip missing targets. [`stat`](../../userspace/apps/files/stat.zig) shows UTC times. `%X`, `%Y`, `%Z` and `%W` print Unix seconds for access, modification, metadata change and birth. A missing birth time appears as `-` or zero seconds. `stat -L` follows the final link. `ls -lu` and `ls -lc` select access and change times. `date -r FILE` formats the last modification.

`/tmp` keeps nanosecond fields. [FatFs](../subsystems/filesystem.md#file-times) stores access dates, two-second modification times and hundredths for creation, all in UTC. The example's modification time becomes `00:00:00` on `/data`. Change time is separate while mounted and uses the last modification time on remount.

### Resizing and probing files

Use a fresh path on the data disk. This example creates a 12345-byte file, edits its third page and checks what happens after shrinking and growing it again.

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

The three probes show `0x00`, `0x43` (the letter `C`) and `0x00`. Each probe opens a fresh shared view. `pages=4 resident=0->1` means the view spans four pages and touching one byte installed one translation. The count applies to the process's view. Other processes can share the underlying data.

`truncate -s bytes file` creates a missing file or sets its exact length on `/data` or `/tmp`. It discards bytes above a smaller length. Growth exposes zeros. [Shared mappings](../userspace/files.md#changing-the-file-size) and `mmap --probe` require `/data`. Touching a page entirely beyond EOF terminates the accessing process with `SIGBUS`.

### Copying and comparing trees

Run this in the guest with a fresh destination. The last command prints `/data/backup/sub/note.txt`. The backup survives a reboot.

```sh
mkdir /tmp/notes
mkdir /tmp/notes/sub
echo hello > /tmp/notes/sub/note.txt
cp -r /tmp/notes /data/backup
cmp /tmp/notes/sub/note.txt /data/backup/sub/note.txt
find /data/backup -name note.txt
```

- `cp [-rnp] source destination` copies binary files between mounts. Use `-r` for a directory and `-n` to reject an existing file. `-p` or `--preserve=timestamps` preserves access and modification times for files and directories within the target filesystem's precision. An existing destination directory receives the source basename. Copying a tree into itself fails.
- `cmp first second` is silent on equality. It reports the first differing byte starting at 1 or the shorter file's length. Exit codes are 0 for equality, 1 for a difference and 2 for an error.
- `find [path] [-name basename]` defaults to `.` and uses an exact, case-sensitive name. The [walker](../../userspace/sdk/directory.zig) handles up to 24 directory levels including the starting directory, subject to available descriptors.

`cp` writes each regular file to a temporary name in the destination directory, synchronizes it, closes it and renames it into place. A failed copy can leave earlier files and directories in the tree. An interrupted process or power loss can also leave a temporary file. The tool copies contents and directory structure only.

## Importing read-only media

Attach one ISO 9660 image or a raw NTFS volume alongside the normal
data disk. The launcher requires a local file with a length divisible
by 512. Choose a path without commas. The NTFS image must start with
the volume boot sector. Extract a partition first if the file contains
a whole disk with a partition table.

```sh
zig build run -j1 -Dmedia=disc.iso
zig build run -j1 -Dmedia=windows.ntfs -Ddata-fs=ext4
```

Use one command at a time. Look for `Mounted /media` on the console.
For example, if the image contains `HELLO.TXT`, run

```sh
ls /media
cat /media/HELLO.TXT
cp /media/HELLO.TXT /data/hello.txt
cmp /media/HELLO.TXT /data/hello.txt
```

Files under `/media` cannot be changed or executed in place.
Use a clean, offline image from a trusted source and keep it unchanged
until shutdown. ISO names come from the primary directory, with a
trailing `;1` removed. Rock Ridge and Joliet alternate names are not
used. NTFS imports ordinary directories and unnamed file data. Encrypted
files, reparse points and alternate streams are excluded. The lean build
supports ISO only. See the [reader limits](../subsystems/filesystem.md#read-only-media).

## Using ext2

Use `zig build run -j1 -Ddata-fs=ext2` for a separate persistent disk.
Choose `ext3` or `ext4` the same way. The launcher creates the matching
`.cater/disks/ext2.img`, `.cater/disks/ext3.img` or `.cater/disks/ext4.img` on first use and
verifies the family and volume on subsequent starts. The default build
supports all three. The [lean build](../../DISTRIBUTION.md#lean-build)
accepts compatible ext2 and ext3 disks. The default `zig build run -j1` continues to use
`.cater/disks/fat32.img`. Each disk has its own files and service configuration.

Try these commands in Cater with an unused directory name.

```sh
mkdir /data/notes
cd /data/notes
echo first > draft
ln draft saved
ln -s draft latest
readlink latest
chmod 400 latest
ls -ld saved
cat saved
chmod 600 saved
echo second >> draft
rm draft
cat saved
readlink latest
poweroff
```

The hard link `saved` retains the file and its permissions. The symbolic
link `latest` keeps the literal text `draft`, so it now dangles. Reboot
with the same option and run `cat /data/notes/saved` to see both lines.
Use `ln -L` to follow a symbolic source before adding a hard link.

The same link and owner operations work in `/tmp`. Use `chmod u=rw,g=r,o= saved`
for a symbolic mode. `ln -sfT saved latest` replaces only the destination
entry. `cp -P latest other` copies the link itself. Recursive copies keep
symbolic targets intact, including dangling links.

### Offline ext2 checks

Stop QEMU before examining a persistent disk. The built-in checker
opens existing images read-only. Creation and test exports require
a new destination name.

```sh
zig build extcheck -j1 -- .cater/disks/ext2.img
zig build extcheck -j1 -- --create ext2 blank.img
zig build test-ext2 -j1 -- --seed blank.img --save result.img
e2fsck -fn result.img
```

The guest test copies its seed. Omit both arguments for an automatically
removed test disk. The following host command creates a compatible
blank seed with e2fsprogs. Use a new filename and a directory where the
current user owns the seed. The test expects no other guest files.

```sh
mke2fs -t ext2 -b 4096 -I 128 -N 1024 -m 0 -O none,filetype,sparse_super,large_file new-seed.img 8192
```

The same commands work with `--create ext3` or `--create ext4` and
`test-ext3` or `test-ext4`. The second boot must recover a file whose
transaction was interrupted during the copy back to the home blocks.

### Import, recover and export

Keep an offline backup. Start with a clean, unpartitioned filesystem.
Use the matching name in an empty working tree or save the copy under
a new name for later use. Never overwrite a persistent image.

```sh
zig build extcheck -j1 -- --protect linux.img .cater/disks/ext4.img
zig build run -j1 -Ddata-fs=ext4
# After poweroff
zig build extcheck -j1 -- .cater/disks/ext4.img
zig build extcheck -j1 -- --export .cater/disks/ext4.img linux-copy.img
e2fsck -fn linux-copy.img
```

`--protect` adds a private recovery log beyond the filesystem.
`--export` writes a plain image with the validated pending transaction
applied to the copy. Both leave the input untouched. A read-only check
reports `replay required` and returns an error when the commit record is
still live. Boot Cater with the protected image to finish replay. Avoid
mounting it on another OS before then. Legacy raw volumes have no recovery
tail. Check a damaged copy with e2fsprogs before importing it again.
See the [supported layout and failure model](../subsystems/filesystem.md#ext2).
