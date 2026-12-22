"""Validate one local message or the commits introduced by a Git range."""

import argparse
import re
import subprocess
import sys
from pathlib import Path

TITLE = re.compile(
    r"(?:feat|fix|refactor|perf|test|docs|build|ci|chore|revert)"
    r"(?:\([a-z][a-z0-9_-]*\))?: [a-z][a-z0-9-]* \S.*"
)
MILESTONE = re.compile(r" \(M[1-9][0-9]*\)$")


def validate(message, merge):
    lines = message.strip("\n").splitlines()
    title = lines[0] if lines else ""
    if not TITLE.fullmatch(title) or title.endswith(".") or title != title.strip():
        return "expected type(scope): imperative summary in English, without a final period"
    if len(title) > 72:
        return "title exceeds 72 characters"
    if len(lines) > 1 and lines[1].strip():
        return "insert a blank line before the body"
    if re.search(r"\bM\d+\b", title):
        if not merge or not MILESTONE.search(title) or len(re.findall(r"\bM\d+\b", title)) != 1:
            return "reserve the trailing (M<number>) for milestone merges"
    if re.search(r"\[(?:skip ci|ci skip|skip actions|actions skip|no ci)\]", message, re.I):
        return "use the workflow change filters or the CI: full footer"


def git(*args):
    return subprocess.check_output(["git", *args], encoding="utf-8").strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--file", type=Path)
    group.add_argument("--range", dest="revisions")
    args = parser.parse_args()
    if args.file:
        text = args.file.read_text(encoding="utf-8")
        text = "\n".join(line for line in text.splitlines() if not line.startswith("#"))
        merge = Path(git("rev-parse", "--git-path", "MERGE_HEAD")).exists()
        messages = [(str(args.file), text, merge)]
    else:
        records = subprocess.check_output(
            ["git", "log", "-z", "--format=%h%x00%P%x00%B", args.revisions],
            encoding="utf-8",
        ).split("\0")
        messages = [(sha, text, len(parents.split()) > 1)
                    for sha, parents, text in zip(records[0::3], records[1::3], records[2::3])]
    failed = False
    for name, text, merge in messages:
        problem = validate(text, merge)
        if problem:
            failed = True
            print(f"{name} - {problem}", file=sys.stderr)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
