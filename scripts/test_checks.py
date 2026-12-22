"""Regression cases for the hooks and workflow selection."""

import re
import unittest
from pathlib import Path

from check_commits import validate
from ci_scope import scope
from check_docs import scan


class Checks(unittest.TestCase):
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
