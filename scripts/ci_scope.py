"""Classify the complete change set. Unknown paths get the integration checks."""

import os
import subprocess


def scope(paths, full):
    if full:
        return "full"
    paths = set(paths)
    paths = {p for p in paths if not p.startswith("docs/") and not p.endswith(".md") and p != "LICENSE"}
    if not paths:
        return "docs"
    if all(p.startswith("scripts/") or p in {"tools/checks/layers.zig", "tools/maintenance/prune.zig"} for p in paths):
        return "host"
    return "integration"


if __name__ == "__main__":
    base = os.environ["BASE"]
    full = os.environ["EVENT"] == "workflow_dispatch"
    if not full:
        message = subprocess.check_output(["git", "show", "-s", "--format=%B", "HEAD"])
        full = b"CI: full" in message.splitlines()
    names = subprocess.check_output(["git", "diff", "--no-renames", "--name-only", "-z", base, "HEAD"])
    paths = names.decode("utf-8", "surrogateescape").split("\0")[:-1]
    print("scope=" + scope(paths, full))
