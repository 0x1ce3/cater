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
PHASES = {"qemu": ["first", "second"], "services": ["service setup", "service restore"]}
ACTIONS = ("save", "check", "msix", "services", "qemu")
COMPLETION = re.compile(r"\[qemu_runner\] ([\w ]+) boot completed in (\d+) ms")
VERSION = re.compile(r"QEMU emulator version (\d+\.\d+\.\d+)\b")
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
    expected = PHASES.get(action, [action])
    if "KERNEL PANIC:" in log or "[UTEST] [FAIL" in log:
        raise ValueError("guest failure in transcript")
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
        if action == "services":
            evidence = {
                "service setup": ["svc: WrongSession", "late failed pid=0 starts=1 last=124",
                                  "web blocked pid=0 starts=1", "svc: line 2: DependencyCycle"],
                "service restore": ["starts=1 last=null auto never notify", "svc: ConfigurationChanged",
                                    "dead failed pid=0 starts=5", "client blocked pid=0 starts=0"],
            }
            if marker[1] not in evidence or any(item not in part for item in evidence[marker[1]]):
                raise ValueError(f"incomplete service evidence on {marker[1]} boot")
        records.append(record)
    if [r["phase"] for r in records] != expected:
        raise ValueError(f"expected boot sequence {expected}")
    if action == "qemu":
        if any(records[0][key] != records[1][key] for key in ("kernel", "user")):
            raise ValueError("suite count changed between boots")
        if (re.findall(r"\[fatcheck\] (\w+) ", log) != ["clean", "replay", "clean"]
                or "Replayed allocation table and root directory" not in log[pos:]):
            raise ValueError("incomplete recovery report")
    elif action == "services":
        if (len(re.findall(r"\[fatcheck\] clean files=2 ", log)) != 2 or
                "[qemu_runner] PASS: service supervision" not in log[pos:]):
            raise ValueError("incomplete service restore")
    elif action == "msix":
        if "[qemu_runner] PASS: four adapters" not in log[pos:]:
            raise ValueError("incomplete interrupt test")
    else:
        count = 6 if action == "check" else 2 * (ARCHES.index(arch) + 1)
        if (f"[exchange] {arch} {action} passed" not in log[pos:] or
                f"[fatcheck] clean files={count} " not in log[pos:]):
            raise ValueError("incomplete exchange")
    return records


def build_read_failure(log):
    """Retry only compiler input failures before any runner or guest output."""
    if any(tag in log for tag in ("[firmware]", "[qemu_runner]", "CPUs online", "[exchange]")):
        return False
    errors = [line for line in log.splitlines() if re.search(r":\d+:\d+: error:", line)]
    return bool(errors) and all(re.search(r":1:1: error: unable to load .+: Unexpected$", e) for e in errors)


def capture(cmd, path):
    retries = []
    for attempt in range(4):
        with path.open("xb") as stream:
            result = subprocess.run(cmd, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT)
        log = path.read_text(encoding="utf-8", errors="replace")
        if result.returncode == 0:
            return log, retries
        if attempt == 3 or not build_read_failure(log):
            result.check_returncode()
        failed = path.with_suffix(f".compile-{attempt + 1}.log")
        path.rename(failed)
        retries.append({"log": failed.name, "sha256": digest(failed)})
        print(f"Retrying compiler input read, retained {failed.name}", flush=True)


def run_case(out, name, directory, arch, action, target, scratch=None):
    filename = f"{name}-{arch}-{action}.log"
    print(f"Running {filename}", flush=True)
    cmd = ["zig", "build", "-j1", f"-Darch={arch}", f"-Dqemu={target['executable']}",
           f"-Dfw-dir={directory}"]
    if action in ("save", "check"):
        cmd += ["test-exchange", "--", action, scratch]
    else:
        cmd.append(f"test-{action}")
    path = out / filename
    log, retries = capture(cmd, path)
    selected = firmware(log, directory)
    if selected != target.setdefault("firmware", selected):
        raise ValueError(f"firmware changed during {filename}")
    target[action] = {"log": filename, "sha256": digest(path), "boots": boot_records(log, arch, action),
                      "compile_retries": retries}


def installation(binaries):
    targets = {}
    for arch in ARCHES:
        path = binaries / ("qemu-system-" + arch + (".exe" if os.name == "nt" else ""))
        version = subprocess.check_output([path, "--version"], text=True, timeout=20).splitlines()[0]
        if not VERSION.match(version):
            raise ValueError(f"unexpected emulator version from {path}")
        targets[arch] = {"executable": str(path), "version": version, "sha256": digest(path)}
    return targets


def compare_pair(profiles, check_firmware=True):
    """Names and installation paths can alias the same binaries or firmware."""
    if len(profiles) != 2:
        raise ValueError("comparison needs two installations")
    left, right = profiles.values()
    for arch in ARCHES:
        a, b = left[arch], right[arch]
        versions = [VERSION.match(t["version"]) for t in (a, b)]
        if not all(versions) or versions[0][1] == versions[1][1] or a["sha256"] == b["sha256"]:
            raise ValueError(f"expected different QEMU releases for {arch}")
        if check_firmware and a["firmware"]["code"]["sha256"] == b["firmware"]["code"]["sha256"]:
            raise ValueError(f"expected different firmware code for {arch}")


def save_report(out, report):
    temporary = out / "report.tmp"
    temporary.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    temporary.replace(out / "report.json")


def run_profile(out, report, name, directory):
    targets = report["profiles"][name]
    scratch = uuid.uuid4().hex
    disk = ROOT / "zig-out" / "img" / f"exchange-{scratch}.img"
    if disk.exists():
        raise FileExistsError(disk)
    try:
        for action in ACTIONS:
            for arch in ARCHES:
                run_case(out, name, directory, arch, action, targets[arch], scratch)
                if action in ("save", "check"):
                    checksum = digest(disk)
                    targets[arch][action]["disk_sha256"] = checksum
                    if action == "check" and checksum != targets[ARCHES[-1]]["save"]["disk_sha256"]:
                        raise ValueError(f"exchange reader modified the disk on {arch}")
                save_report(out, report)
    finally:
        disk.unlink(missing_ok=True)


def run_cross_checks(out, report, dirs):
    """Keep the emulator fixed and switch only the EDK2 installation."""
    profiles = report["profiles"]
    compare_pair(profiles)
    first, second = profiles
    for name, other in ((first, second), (second, first)):
        for arch in ARCHES:
            target = profiles[name][arch]
            pair = {"executable": target["executable"], "firmware": profiles[other][arch]["firmware"]}
            run_case(out, f"{name}.cross", dirs[other], arch, "msix", pair)
            target["cross"] = {"firmware_from": other, **pair["msix"]}
            save_report(out, report)


def verify_case(out, name, arch, action, case, selected):
    filename = f"{name}-{arch}-{action}.log"
    path = out / filename
    if case["log"] != filename or path.resolve().parent != out or digest(path) != case["sha256"]:
        raise ValueError(f"invalid transcript {filename}")
    log = path.read_text(encoding="utf-8", errors="replace")
    for attempt, previous in enumerate(case["compile_retries"], 1):
        failed = path.with_suffix(f".compile-{attempt}.log")
        if (attempt > 3 or failed.name != previous["log"] or failed.resolve().parent != out or
                digest(failed) != previous["sha256"] or
                not build_read_failure(failed.read_text(encoding="utf-8", errors="replace"))):
            raise ValueError(f"invalid compiler retry in {filename}")
    if action in ("save", "check"):
        checks = re.findall(r"\[fatcheck\] clean [^\r\n]+ sha256=([0-9a-f]{64}) unchanged", log)
        if checks != [case["disk_sha256"]]:
            raise ValueError(f"invalid disk digest in {filename}")
    if boot_records(log, arch, action) != case["boots"]:
        raise ValueError(f"boot evidence changed in {filename}")
    matches = FIRMWARE.findall(log)
    if len(matches) != 1:
        raise ValueError(f"missing firmware selection in {filename}")
    code, template, size = matches[0]
    # Logs made on Windows can be inspected on Unix and vice versa.
    variables = selected["vars"]
    expected = "generated" if variables == "generated" else variables["file"]
    if (code.replace("\\", "/").split("/")[-1] != selected["code"]["file"] or
            template.replace("\\", "/").split("/")[-1] != expected or int(size) != selected["bank_bytes"]):
        raise ValueError(f"wrong firmware selection in {filename}")


def verify_report(out, report):
    """Recheck archived serial evidence without either installed emulator."""
    profiles = report["profiles"]
    if not report["complete"] or not profiles:
        raise ValueError("incomplete platform report")
    if report["comparison"]:
        compare_pair(profiles)
    suite_counts = set()
    for name, targets in profiles.items():
        if not re.fullmatch(r"[a-zA-Z0-9_-]+", name) or set(targets) != set(ARCHES):
            raise ValueError("invalid profile or architecture list")
        for arch, target in targets.items():
            for action in ACTIONS:
                verify_case(out, name, arch, action, target[action], target["firmware"])
            if target["check"]["disk_sha256"] != targets[ARCHES[-1]]["save"]["disk_sha256"]:
                raise ValueError(f"inconsistent exchange for {name} on {arch}")
            first = target["qemu"]["boots"][0]
            suite_counts.add((first["kernel"], first["user"]))
            if report["comparison"]:
                cross = target["cross"]
                other = cross["firmware_from"]
                if other == name or other not in profiles:
                    raise ValueError("cross check must use the other firmware")
                verify_case(out, f"{name}.cross", arch, "msix", cross, profiles[other][arch]["firmware"])
    if len(suite_counts) != 1:
        raise ValueError("different suite counts across platforms")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--profile", action="append", nargs=3,
                      metavar=("NAME", "QEMU_BIN_DIR", "EDK2_DIR"))
    mode.add_argument("--inspect", nargs=2, metavar=("ARCH", "QEMU_LOG"),
                      help="check an existing test-qemu transcript without launching a guest")
    mode.add_argument("--inspect-services", nargs=2, metavar=("ARCH", "SERVICE_LOG"),
                      help="check a service setup and restore transcript without a guest")
    mode.add_argument("--verify", type=Path, metavar="REPORT",
                      help="verify archived transcripts and hashes without QEMU")
    parser.add_argument("--compare", action="store_true",
                        help="require two QEMU versions and EDK2 revisions and swap firmware for MSI-X")
    args = parser.parse_args()
    if args.compare and (not args.profile or len(args.profile) != 2):
        parser.error("--compare requires exactly two profiles")
    if args.verify:
        path = args.verify.resolve(strict=True)
        verify_report(path.parent, json.loads(path.read_text(encoding="utf-8")))
        print("Verified archived platform report")
        return
    if args.inspect or args.inspect_services:
        arch, path = args.inspect or args.inspect_services
        if arch not in ARCHES:
            parser.error("unknown guest architecture")
        log = Path(path).read_text(encoding="utf-8", errors="replace")
        action = "services" if args.inspect_services else "qemu"
        print(json.dumps(boot_records(log, arch, action), indent=2))
        return
    names = [name for name, _, _ in args.profile]
    if len(set(n.casefold() for n in names)) != len(names) or any(
            not re.fullmatch(r"[a-zA-Z0-9_-]+", n) for n in names):
        parser.error("use distinct profile names with letters, digits, underscores or hyphens")
    root = ROOT / "zig-out" / "platforms"
    root.mkdir(exist_ok=True, parents=True)
    out = Path(tempfile.mkdtemp(dir=root))
    print(f"Reports in {out}", flush=True)
    report = {"complete": False, "comparison": args.compare, "profiles": {}}
    dirs = {}
    try:
        for name, binaries, directory in args.profile:
            dirs[name] = Path(directory).resolve(strict=True)
            report["profiles"][name] = installation(Path(binaries).resolve(strict=True))
        if args.compare:
            compare_pair(report["profiles"], check_firmware=False)
        save_report(out, report)
        for name in names:
            run_profile(out, report, name, dirs[name])
        if args.compare:
            run_cross_checks(out, report, dirs)
        for profile in report["profiles"].values():
            for target in profile.values():
                if digest(Path(target["executable"])) != target["sha256"]:
                    raise ValueError("emulator changed during the run")
        verify_report(out, {**report, "complete": True})
        report["complete"] = True
    finally:
        save_report(out, report)
    print(f"Passed {len(names)} profiles on {len(ARCHES)} architectures")


if __name__ == "__main__":
    main()
