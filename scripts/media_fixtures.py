"""Create fresh import volumes for test-media with external Linux tools."""

import argparse
import subprocess
from pathlib import Path


def create(folder):
    folder.mkdir()
    tree = folder / "disc"
    tree.mkdir()
    (tree / "NESTED").mkdir()
    (tree / "NESTED/INNER.TXT").write_bytes(b"Nested import\n")
    (tree / "HELLO.TXT").write_bytes(b"Cater import works\n")
    (tree / "BLOCKS.BIN").write_bytes(bytes(range(256)) * 48 + b"x")
    (tree / "EMPTY.TXT").touch()
    # Force the root directory to cross a logical block boundary.
    for i in range(64):
        (tree / f"Z{i:02}.TXT").write_bytes(b"extra\n")
    subprocess.run(["genisoimage", "-o", folder / "test.iso", "-V", "CATER",
                    "-iso-level", "2", "-J", "-R", tree], check=True)
    volume = folder / "test.ntfs"
    with volume.open("xb") as stream:
        stream.truncate(32 * 1024 * 1024)
    subprocess.run(["mkntfs", "-F", "-Q", "-s", "512", "-p", "0", "-H", "1",
                    "-S", "1", volume], check=True)
    for name in ("HELLO.TXT", "BLOCKS.BIN", "EMPTY.TXT", "Two words.txt"):
        source = "HELLO.TXT" if name == "Two words.txt" else name
        subprocess.run(["ntfscp", "-f", volume, tree / source, "/" + name], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="new directory for both fixtures")
    create(parser.parse_args().directory)
