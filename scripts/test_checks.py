"""Regression cases for the hooks and workflow selection."""

import hashlib
import re
from subprocess import CompletedProcess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from check_commits import validate
from check_images import LOADERS, TEST_FILES, check_files, system_files
from fetch_dependencies import fetch, retryable
from media_fixtures import create as create_media
from ci_scope import scope
from check_docs import scan
from platform_matrix import (ARCHES, boot_records, build_read_failure, compare_pair,
                             digest, firmware, verify_case, verify_report)


def load_tests(loader, tests, pattern):
    """Include the host checks shipped with every physical board port."""
    root = Path(__file__).resolve().parents[1]
    tests.addTests(loader.discover(str(root / "boards"), top_level_dir=str(root)))
    return tests


class Checks(unittest.TestCase):
    def test_fetch_diagnostics(self):
        errors = ("./build.zig.zon:16:20: error: unable to discover remote git server capabilities: ProtocolError\n"
                  "    .url = ...\n"
                  r".\build.zig.zon:20:20: error: unable to unpack git files: ReadFailed")
        self.assertTrue(retryable(errors))
        self.assertFalse(retryable(errors + "\n./build.zig.zon:28:20: error: hash mismatch"))
        self.assertFalse(retryable("kernel/main.zig:1:1: error: unable to unpack git files: ReadFailed"))
        self.assertFalse(retryable("no diagnostics"))

    @patch("fetch_dependencies.print")
    @patch("fetch_dependencies.time.sleep")
    @patch("fetch_dependencies.subprocess.run")
    def test_fetch_retries(self, run, sleep, _print):
        failure = CompletedProcess([], 1, "./build.zig.zon:20:20: error: unable to unpack git files: ReadFailed")
        run.side_effect = [failure, CompletedProcess([], 0, "")]
        self.assertEqual(fetch(), 0)
        self.assertEqual(run.call_count, 2)
        self.assertIn("--fetch=needed", run.call_args.args[0])
        sleep.assert_called_once_with(5)
        run.reset_mock(side_effect=True)
        run.return_value = failure
        self.assertEqual(fetch(), 1)
        self.assertEqual(run.call_count, 4)
        run.reset_mock()
        run.return_value = CompletedProcess([], 2, "error: hash mismatch")
        self.assertEqual(fetch(), 2)
        self.assertEqual(run.call_count, 1)

    def test_image_profiles(self):
        root = Path(__file__).resolve().parents[1] / "config/rootfs"
        for arch in LOADERS:
            expected = system_files(arch)
            self.assertTrue(expected.isdisjoint(TEST_FILES))
            files = dict.fromkeys(expected, (0o755, bytes(32)))
            for name in ("etc/hosts", "etc/motd", "etc/os-release"):
                files[name] = (0o644, hashlib.sha256((root / name).read_bytes()).digest())
            check_files(files, expected)
            with self.assertRaisesRegex(ValueError, "extra"):
                check_files(files | {"lib/libplugin.so": (0o644, bytes(32))}, expected)
            with self.assertRaisesRegex(ValueError, "missing"):
                check_files(files, expected | TEST_FILES)
            with self.assertRaisesRegex(ValueError, "mode"):
                check_files(files | {"bin/init": (0o644, bytes(32))}, expected)
            with self.assertRaisesRegex(ValueError, "wrong config"):
                check_files(files | {"etc/hosts": (0o644, bytes(32))}, expected)

    def test_media_inputs(self):
        with tempfile.TemporaryDirectory() as root, patch("media_fixtures.subprocess.run") as run:
            folder = Path(root) / "new media"
            create_media(folder)
            commands = [call.args[0] for call in run.call_args_list]
            self.assertEqual([cmd[0] for cmd in commands], ["genisoimage", "mkntfs"] + ["ntfscp"] * 4)
            self.assertEqual(commands[-1][-1], "/Two words.txt")
            self.assertTrue(all(call.kwargs["check"] for call in run.call_args_list))
            self.assertEqual((folder / "test.ntfs").stat().st_size, 32 * 1024 * 1024)
            data = (folder / "disc/BLOCKS.BIN").read_bytes()
            self.assertEqual(hashlib.sha256(data).hexdigest(),
                             "1cc81d96965c461696522916a912570538e2c23be0f9cbbe890cda8a9f08319b")
            self.assertEqual(len(list((folder / "disc").glob("Z*.TXT"))), 64)
            (folder / "disc/HELLO.TXT").write_bytes(b"keep")
            with self.assertRaises(FileExistsError):
                create_media(folder)
            self.assertEqual((folder / "disc/HELLO.TXT").read_bytes(), b"keep")
            self.assertEqual(run.call_count, len(commands))

    def test_platform_firmware(self):
        with tempfile.TemporaryDirectory(prefix="Cater pair ") as root:
            folder = Path(root).resolve()
            code = folder / "code.fd"
            code.write_bytes(b"code")
            line = f"[firmware] code={code} vars=generated bank=540672\n"
            record = firmware(line, folder)
            self.assertEqual(record["code"]["file"], code.name)
            self.assertEqual(record["vars"], "generated")
            code.write_bytes(b"revision")
            self.assertNotEqual(record, firmware(line, folder))
            with self.assertRaises(ValueError):
                firmware(line, folder.parent)
            with self.assertRaises(ValueError):
                firmware(line + line, folder)

    def test_platform_pair(self):
        def target(version, binary, code):
            return {a: {"version": f"QEMU emulator version {version} (package)",
                        "sha256": binary, "firmware": {"code": {"sha256": code}}} for a in ARCHES}

        first = target("10.2.0", "x", "a")
        other = target("11.2.0", "y", "b")
        compare_pair({"first": first, "other": other})
        for invalid in (target("10.2.0", "y", "b"), target("11.2.0", "x", "b"),
                        target("11.2.0", "y", "a")):
            with self.assertRaises(ValueError):
                compare_pair({"first": first, "other": invalid})
        other["x86_64"]["firmware"] = first["x86_64"]["firmware"]
        with self.assertRaises(ValueError):
            compare_pair({"first": first, "other": other})
        with self.assertRaises(ValueError):
            compare_pair({"first": first})

    def test_compiler_retry_boundaries(self):
        failed = 'x.zig:1:1: error: unable to load "foo.zig": Unexpected\n'
        self.assertTrue(build_read_failure(failed + failed))
        for line in ("[firmware] code=test", "[qemu_runner] timeout", "4/4 CPUs online",
                     "x.zig:2:4: error: unknown symbol"):
            self.assertFalse(build_read_failure(failed + line))
        self.assertFalse(build_read_failure("ordinary compiler failure"))

    def test_archived_exchange(self):
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root).resolve()
            code = {"code": {"file": "UEFI.fd"}, "vars": "generated", "bank_bytes": 100}
            record = ("[firmware] code=C:\\Programs\\UEFI.fd vars=generated bank=100\n"
                      "posix-linux-abi (aarch64)\n4/4 CPUs online\nIRQ controller GICv3\n"
                      "PCIe ECAM at 0x4000\nPCI memory assigned=0\n"
                      "VirtIO block device (MMIO)\nVirtIO Ethernet (MMIO)\n"
                      "[qemu_runner] check boot completed in 15 ms\n"
                      f"[fatcheck] clean files=6 dirs=1 sha256={'a' * 64} unchanged\n"
                      "[exchange] aarch64 check passed\n")
            path = folder / "old-aarch64-check.log"
            path.write_text(record, encoding="utf-8")
            case = {"log": path.name, "sha256": digest(path), "compile_retries": [],
                    "disk_sha256": "a" * 64, "boots": boot_records(record, "aarch64", "check")}
            verify_case(folder, "old", "aarch64", "check", case, code)
            for wrong in ({"disk_sha256": "b" * 64}, {"log": "other.log"}, {"boots": []}):
                with self.assertRaises(ValueError):
                    verify_case(folder, "old", "aarch64", "check", {**case, **wrong}, code)
            path.write_text(record + "changed", encoding="utf-8")
            with self.assertRaises(ValueError):
                verify_case(folder, "old", "aarch64", "check", case, code)
            with self.assertRaises(ValueError):
                verify_report(folder, {"complete": False, "profiles": {}})

    def test_complete_boot_transcripts(self):
        def boot(phase):
            return ("posix-linux-abi (aarch64)\n4/4 CPUs online\nIRQ controller GICv3\n"
                    "PCIe ECAM at 0x4000\nPCI memory assigned=0\n"
                    "VirtIO block device (MMIO)\nVirtIO Ethernet (MMIO)\n"
                    "[ktest] [PASS 1/1]\n[UTEST] [PASS 1/2]\n[UTEST] [PASS 2/2]\n"
                    "[UTEST] PCI interrupts msix=0\n[KTEST] ALL TESTS PASSED\n"
                    f"[qemu_runner] {phase} boot completed in 15 ms\n")

        between = "[fatcheck] clean files=3\n[fatcheck] replay files=3\n"
        end = "Replayed allocation table and root directory\n[fatcheck] clean files=1\n"
        log = boot("first") + between + boot("second") + end
        records = boot_records(log, "aarch64", "qemu")
        self.assertEqual([r["user"] for r in records], [2, 2])
        for invalid in (log.replace("first", "second"), log.replace("4/4", "3/4"),
                        log.replace("1/2", "2/2", 1), log.replace("replay", "clean"),
                        log.replace("GICv3", "PLIC"), log.replace("IRQ controller ", ""),
                        boot("second") + end, log.replace(end, "")):
            with self.assertRaises(ValueError):
                boot_records(invalid, "aarch64", "qemu")
        with self.assertRaises(ValueError):
            boot_records(log, "x86_64", "qemu")

    def test_service_phases(self):
        platform = ("posix-linux-abi (x86_64)\n4/4 CPUs online\nIRQ controller IOAPIC\n"
                    "PCIe ECAM at 0x4000\nPCI memory assigned=0\n"
                    "VirtIO block device (PCI)\nVirtIO Ethernet (PCI)\n")
        setup = (platform + "svc: WrongSession\nlate failed pid=0 starts=1 last=124\n"
                 "web blocked pid=0 starts=1\nsvc: line 2: DependencyCycle\n"
                 "[qemu_runner] service setup boot completed in 10 ms\n"
                 "[fatcheck] clean files=2 dirs=1\n")
        restore = (platform + "starts=1 last=null auto never notify\nsvc: ConfigurationChanged\n"
                   "dead failed pid=0 starts=5\nclient blocked pid=0 starts=0\n"
                   "[qemu_runner] service restore boot completed in 11 ms\n"
                   "[fatcheck] clean files=2 dirs=1\n[qemu_runner] PASS: service supervision\n")
        log = setup + restore
        self.assertEqual([b["ms"] for b in boot_records(log, "x86_64", "services")], [10, 11])
        for bad in (restore, restore + setup, log.replace("WrongSession", "OK"),
                    log.replace("files=2", "files=0", 1), log.replace("starts=5", "starts=3"),
                    log.replace("ConfigurationChanged", ""), log.replace("PASS:", "FAIL:")):
            with self.assertRaises(ValueError):
                boot_records(bad, "x86_64", "services")

    def test_messages(self):
        self.assertIsNone(validate("fix(ke): protect the run queue", False))
        self.assertIsNone(validate("feat(net): add address queries (M12)\n\nCI: full", True))
        for title in ["Fix: topic", "feat(a,b): add queues", "docs: edit guide.",
                      "fix: trim logs (M8)", "test: add coverage [skip ci]",
                      "docs: update guide\nbody", "fix: repair " + "x" * 61]:
            self.assertIsNotNone(validate(title, False), title)

    def test_fragments(self):
        text = "# Main title\n## A and B\n## A and B\n~~~\n# Ignored\n~~~\n[go](#a-and-b-1)"
        headings, links, fence = scan(text)
        self.assertEqual(headings, {"main-title", "a-and-b", "a-and-b-1"})
        self.assertEqual(links, [(7, "#a-and-b-1")])
        self.assertIsNone(fence)

    def test_guest_markers(self):
        # Catch forgotten registration before waiting for a two-boot QEMU run.
        guest = Path(__file__).resolve().parents[1] / "userspace" / "tests"
        support = (guest / "support.zig").read_text(encoding="utf-8")
        count = int(re.search(r"pub const count = (\d+);", support)[1])
        ids = {int(n) for p in guest.glob("*.zig")
               for n in re.findall(r"\bpassed\((\d+)\)", p.read_text(encoding="utf-8"))}
        self.assertEqual(ids, set(range(1, count + 1)))
        # Actual order, per-boot alternatives and title prefixes stay independently
        # checked by the host against the guest transcript.
        report = (guest.parents[1] / "tools" / "qemu" / "suite_report.zig").read_text(encoding="utf-8")
        titles = report.split("pub fn mismatch(", 1)[1].split("return check(output", 1)[0]
        self.assertEqual(len(re.findall(r'(?m)^\s*(?:if \(.+\) )?".*",\s*$', titles)), count)

    def test_scope(self):
        self.assertEqual(scope(["README.md", "docs/guide.md"], False), "docs")
        self.assertEqual(scope(["scripts/check_docs.py"], False), "host")
        for path in ["build.zig", "userspace/init/main.zig", "kernel/main.zig", ".github/workflows/ci.yml", "unknown"]:
            self.assertEqual(scope(["README.md", path], False), "integration")
        self.assertEqual(scope([], True), "full")


if __name__ == "__main__":
    unittest.main()
