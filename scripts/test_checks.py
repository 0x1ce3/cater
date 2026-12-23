"""Regression cases for the hooks and workflow selection."""

import re
import tempfile
import unittest
from pathlib import Path

from check_commits import validate
from ci_scope import scope
from check_docs import scan
from platform_matrix import boot_records, firmware


class Checks(unittest.TestCase):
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

    def test_complete_boot_transcripts(self):
        def boot(phase):
            return ("posix-linux-abi (aarch64)\n4/4 CPUs online\nIRQ controller GICv3\n"
                    "PCIe ECAM at 0x4000\nPCI memory assigned=0\n"
                    "VirtIO block device (MMIO)\nVirtIO Ethernet (MMIO)\n"
                    "[ktest] [PASS 1/1]\n[UTEST] [PASS 1/2]\n[UTEST] [PASS 2/2]\n"
                    "[UTEST] PCI interrupts msix=0\n[KTEST] ALL TESTS PASSED\n"
                    f"[qemu_runner] {phase} boot completed in 15 ms\n")

        between = "[fatcheck] clean files=3\n[fatcheck] replay files=3\n"
        end = "Recovered FAT mirror and directory, journal clean\n[fatcheck] clean files=1\n"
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
        guest = Path(__file__).resolve().parents[1] / "user" / "tests"
        support = (guest / "support.zig").read_text(encoding="utf-8")
        count = int(re.search(r"pub const count = (\d+);", support)[1])
        ids = {int(n) for p in guest.glob("*.zig")
               for n in re.findall(r"\bpassed\((\d+)\)", p.read_text(encoding="utf-8"))}
        self.assertEqual(ids, set(range(1, count + 1)))
        # Actual order, per-boot alternatives and title prefixes stay independently
        # checked by the host against the guest transcript.
        report = (guest.parents[1] / "tools" / "suite_report.zig").read_text(encoding="utf-8")
        titles = report.split("pub fn mismatch(", 1)[1].split("return check(output", 1)[0]
        self.assertEqual(len(re.findall(r'(?m)^\s*(?:if \(.+\) )?".*",\s*$', titles)), count)

    def test_scope(self):
        self.assertEqual(scope(["README.md", "docs/guide.md"], False), "docs")
        self.assertEqual(scope(["scripts/check_docs.py"], False), "host")
        for path in ["build.zig", "user/apps/init.zig", "src/main.zig", ".github/workflows/ci.yml", "unknown"]:
            self.assertEqual(scope(["README.md", path], False), "integration")
        self.assertEqual(scope([], True), "full")


if __name__ == "__main__":
    unittest.main()
