"""Run Cater's serial acceptance checks for explicit QEMU/EDK2 pairs."""

import argparse
import hashlib
import json
import os
import re
import subprocess
import tempfile
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONTROLLERS = {"riscv64": {"PLIC", "APLIC", "APLIC-IMSIC"},
               "aarch64": {"GICv3"}, "x86_64": {"IOAPIC"}}
# The RISC-V writer creates the disk and the other writers extend it.
ARCHES = tuple(CONTROLLERS)
COMPLETION = re.compile(r"\[qemu_runner\] (\w+) boot completed in (\d+) ms")
FIRMWARE = re.compile(r"^\[firmware\] code=(.+) vars=(.+) bank=(\d+)$", re.M)


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def firmware(log, directory):
    matches = FIRMWARE.findall(log)
    if len(matches) != 1:
        raise ValueError("missing or ambiguous firmware selection")
    code, template, bank = matches[0]
    result = {"bank_bytes": int(bank)}
    for key, name in (("code", code), ("vars", template)):
        if key == "vars" and name == "generated":
            result[key] = name
            continue
        path = Path(name)
        if path.parent.resolve() != directory:
            raise ValueError(f"firmware from another installation: {path}")
        result[key] = {"file": path.name, "sha256": digest(path)}
    return result


def boot_records(log, arch, action):
    """The Zig runner also checks every suite title, phase and device binding."""
    expected = ["first", "second"] if action == "qemu" else [action]
    records = []
    pos = 0
    for marker in COMPLETION.finditer(log):
        part = log[pos:marker.start()]
        pos = marker.end()
        if f"posix-linux-abi ({arch})" not in part or "4/4 CPUs online" not in part:
            raise ValueError(f"wrong CPU count or Linux ABI for {arch}")
        resources = {}
        for key in ("IRQ controller ", "PCIe ECAM at ", "PCI memory assigned=",
                    "VirtIO block device (", "VirtIO Ethernet ("):
            lines = [line[line.index(key):] for line in part.splitlines() if key in line]
            if not lines:
                raise ValueError(f"no {key}record on {marker[1]} boot")
            resources[key.split(" (")[0].split("=")[0].strip()] = lines
        controller = resources["IRQ controller"][0].split()
        if len(controller) < 3 or controller[2] not in CONTROLLERS[arch]:
            raise ValueError(f"wrong interrupt controller for {arch}")
        record = {"phase": marker[1], "ms": int(marker[2]), "resources": resources}
        if action == "qemu":
            routes = re.findall(r"\[UTEST\] (PCI interrupts msix=.*)", part)
            if len(routes) != 1 or part.count("[KTEST] ALL TESTS PASSED") != 1:
                raise ValueError("incomplete routing or suite report")
            record["interrupts"] = routes[0]
            for field, prefix in (("kernel", "[ktest]"), ("user", "[UTEST]")):
                passes = re.findall(re.escape(prefix) + r" \[PASS (\d+)/(\d+)\]", part)
                if not passes or passes != [(str(i), str(len(passes))) for i in range(1, len(passes) + 1)]:
                    raise ValueError(f"incomplete {field} suite records")
                record[field] = len(passes)
        records.append(record)
    if [r["phase"] for r in records] != expected:
        raise ValueError(f"expected boot sequence {expected}")
    if action == "qemu":
        if any(records[0][key] != records[1][key] for key in ("kernel", "user")):
            raise ValueError("suite count changed between boots")
        if (re.findall(r"\[fatcheck\] (\w+) ", log) != ["clean", "replay", "clean"]
                or "Recovered FAT mirror and directory, journal clean" not in log[pos:]):
            raise ValueError("incomplete recovery report")
    elif action == "msix":
        if "[qemu_runner] PASS: four adapters" not in log[pos:]:
            raise ValueError("incomplete interrupt test")
    elif f"[exchange] {arch} {action} passed" not in log[pos:]:
        raise ValueError("incomplete exchange")
    return records


def run_case(out, name, directory, arch, action, target, scratch):
    filename = f"{name}-{arch}-{action}.log"
    print(f"Running {filename}", flush=True)
    cmd = ["zig", "build", "-j1", f"-Darch={arch}", f"-Dqemu={target['executable']}",
           f"-Dfw-dir={directory}"]
    if action in ("save", "check"):
        cmd += ["test-exchange", "--", action, scratch]
    else:
        cmd.append(f"test-{action}")
    path = out / filename
    with path.open("xb") as stream:
        subprocess.run(cmd, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT, check=True)
    log = path.read_text(encoding="utf-8", errors="replace")
    selected = firmware(log, directory)
    if selected != target.setdefault("firmware", selected):
        raise ValueError(f"firmware changed during {filename}")
    target[action] = {"log": filename, "boots": boot_records(log, arch, action)}


def run_profile(out, name, binaries, directory, targets):
    for arch in ARCHES:
        path = binaries / ("qemu-system-" + arch + (".exe" if os.name == "nt" else ""))
        version = subprocess.check_output([path, "--version"], text=True).splitlines()[0]
        targets[arch] = {"executable": str(path), "version": version}
    scratch = uuid.uuid4().hex
    disk = ROOT / "zig-out" / "img" / f"exchange-{scratch}.img"
    if disk.exists():
        raise FileExistsError(disk)
    try:
        for action in ("save", "check", "msix", "qemu"):
            for arch in ARCHES:
                run_case(out, name, directory, arch, action, targets[arch], scratch)
    finally:
        disk.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--profile", action="append", nargs=3,
                      metavar=("NAME", "QEMU_BIN_DIR", "EDK2_DIR"))
    mode.add_argument("--inspect", nargs=2, metavar=("ARCH", "QEMU_LOG"),
                      help="check an existing test-qemu transcript without launching a guest")
    args = parser.parse_args()
    if args.inspect:
        arch, path = args.inspect
        if arch not in ARCHES:
            parser.error("unknown guest architecture")
        log = Path(path).read_text(encoding="utf-8", errors="replace")
        print(json.dumps(boot_records(log, arch, "qemu"), indent=2))
        return
    names = [name for name, _, _ in args.profile]
    if len(set(n.casefold() for n in names)) != len(names) or any(
            not re.fullmatch(r"[a-zA-Z0-9_-]+", n) for n in names):
        parser.error("use distinct profile names with letters, digits, underscores or hyphens")
    root = ROOT / "zig-out" / "platforms"
    root.mkdir(exist_ok=True, parents=True)
    out = Path(tempfile.mkdtemp(dir=root))
    print(f"Reports in {out}", flush=True)
    report = {"complete": False, "profiles": {}}
    try:
        for name, binaries, directory in args.profile:
            targets = report["profiles"][name] = {}
            run_profile(out, name, Path(binaries).resolve(strict=True),
                        Path(directory).resolve(strict=True), targets)
        report["complete"] = True
    finally:
        (out / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"Passed {len(names)} profiles on {len(ARCHES)} architectures")


if __name__ == "__main__":
    main()
