"""Regression cases for the hooks and workflow selection."""

import unittest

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

    def test_scope(self):
        self.assertEqual(scope(["README.md", "docs/guide.md"], False), "docs")
        self.assertEqual(scope(["scripts/check_docs.py"], False), "host")
        for path in ["build.zig", "user/apps/init.zig", "src/main.zig", ".github/workflows/ci.yml", "unknown"]:
            self.assertEqual(scope(["README.md", path], False), "integration")
        self.assertEqual(scope([], True), "full")


if __name__ == "__main__":
    unittest.main()
