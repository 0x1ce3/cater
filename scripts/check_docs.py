"""Check repository-relative Markdown links and heading fragments offline."""

import posixpath
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote, urlsplit


def slug(text):
    text = re.sub(r"\[([^]]+)\]\([^)]+\)", r"\1", text)
    return re.sub(r"[^\w -]", "", text.lower()).replace(" ", "-")


def scan(text):
    headings = set()
    links = []
    fence = None
    for number, line in enumerate(text.splitlines(), 1):
        if line.lstrip().startswith(("```", "~~~")):
            mark = line.lstrip()[:3]
            if fence is None:
                fence = mark
            elif fence == mark:
                fence = None
            continue
        if fence:
            continue
        if match := re.match(r"^#{1,6} (.+)", line):
            name = slug(match[1].strip())
            candidate = name
            i = 0
            while candidate in headings:
                i += 1
                candidate = f"{name}-{i}"
            headings.add(candidate)
        for target in re.findall(r"\]\(([^)\s]+)\)", line):
            links.append((number, target))
    return headings, links, fence


def main():
    files = set(subprocess.check_output(
        ["git", "ls-files", "-co", "--exclude-standard", "-z"]
    ).decode().split("\0"))
    dirs = {str(d.as_posix()) for path in files for d in Path(path).parents}
    docs = {p: scan(Path(p).read_text(encoding="utf-8")) for p in files
            if p.endswith(".md") and Path(p).is_file()}
    found = files | dirs
    failures = []
    checked = 0
    for src, (_, links, fence) in sorted(docs.items()):
        if fence:
            failures.append(f"{src} has an unclosed code block")
        for line, link in links:
            url = urlsplit(link)
            if url.scheme or url.netloc:
                continue
            checked += 1
            path = posixpath.normpath(posixpath.join(posixpath.dirname(src), unquote(url.path))) if url.path else src
            if (path not in found or not Path(path).exists()
                    or (url.fragment and path in docs and unquote(url.fragment) not in docs[path][0])):
                failures.append(f"{src}:{line} {link}")
    for error in failures:
        print(error, file=sys.stderr)
    print(f"Checked {checked} local links in {len(docs)} documents, {len(failures)} errors")
    return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main())
