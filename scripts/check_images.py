"""Check the actual install prefixes of the three Cater boot configurations."""

import argparse
import hashlib
import re
import tarfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
LOADERS = {
    "riscv64": "lib/ld-linux-riscv64-lp64d.so.1",
    "aarch64": "lib/ld-linux-aarch64.so.1",
    "x86_64": "lib64/ld-linux-x86-64.so.2",
}
TEST_FILES = {
    "bin/utest", "bin/musl-test", "bin/dynamic-test", "bin/glibc-test",
    "lib/libplugin.so", "lib/libcounter.so",
}


def system_files(arch):
    manifest = (ROOT / "tools/maintenance/artifacts.zig").read_text(encoding="utf-8")
    commands = re.findall(r'\.name = "([^"]+)", \.source = "(userspace/[^"]+)"', manifest)
    programs = {f"bin/{name}" for name, path in commands if not path.startswith("userspace/tests/")}
    if not {"bin/init", "bin/sh", "bin/svc"} <= programs or len(commands) != len(programs) + 1:
        raise ValueError("incomplete or duplicate program manifest")
    return programs | {
        "etc/motd", "etc/hosts", "etc/os-release", "etc/musl-COPYRIGHT",
        "bin/getconf", "bin/busybox", "usr/bin/busybox", "usr/gnu/busybox",
        "lib/libc.so.6", "lib/libm.so.6", "lib/libpthread.so.0", "lib/libresolv.so.2",
        f"lib/ld-musl-{arch}.so.1", LOADERS[arch],
    }


def check_files(files, expected):
    if set(files) != expected:
        raise ValueError(f"missing {sorted(expected - set(files))}, extra {sorted(set(files) - expected)}")
    for name, (mode, _) in files.items():
        if name.startswith(("bin/", "usr/")) and mode != 0o755:
            raise ValueError(f"unexpected executable mode on {name}")
    for name in ("etc/hosts", "etc/motd", "etc/os-release"):
        data = (ROOT / "config/rootfs" / name).read_bytes()
        if files[name] != (0o644, hashlib.sha256(data).digest()):
            raise ValueError(f"wrong config or permissions on {name}")


def inspect(prefix, arch, profile):
    base = prefix / profile
    initrd = base / "img/initrd.tar"
    files = {}
    with tarfile.open(initrd, "r:") as tar:
        for item in tar:
            if item.isdir():
                continue
            if not item.isfile() or item.name in files or not item.size:
                raise ValueError(f"unexpected archive member {item.name}")
            files[item.name] = (item.mode, hashlib.sha256(tar.extractfile(item).read()).digest())
    expected = system_files(arch)
    check_files(files, expected if profile == "system" else expected | TEST_FILES)

    selftest = profile == "selftest"
    kernel = (base / "bin" / ("cater-ktest.elf" if selftest else "cater.elf")).read_bytes()
    for marker in (b"/bin/utest", b"All 8 Kernel Integration Suites Passed"):
        if (marker in kernel) != selftest:
            raise ValueError(f"{profile} kernel disagrees with boot policy for {marker!r}")
    image = (base / "img" / f"cater-{arch}.img").read_bytes()
    # The EFI writer populates a fresh FAT32 partition sequentially.
    for path, data in (("kernel", kernel), ("initrd", initrd.read_bytes()),
                       ("menu", (ROOT / "config/limine.conf").read_bytes())):
        if data not in image:
            raise ValueError(f"{profile} EFI image does not contain the selected {path}")
    print(f"{arch} {profile}: {len(files)} files, matching kernel, archive and menu")
    return files


def check(prefix, arch):
    system = inspect(prefix, arch, "system")
    probes = inspect(prefix, arch, "probes")
    selftest = inspect(prefix, arch, "selftest")
    if probes != selftest or any(probes[name] != record for name, record in system.items()):
        raise ValueError("shared file contents or permissions differ across boot modes")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("arch", choices=LOADERS)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    check(args.directory, args.arch)
