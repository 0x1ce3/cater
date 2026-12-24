"""Exercise the firmware contract using a synthetic device tree."""

import hashlib
import io
import lzma
from pathlib import Path
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

from .. import fit
from . import pack


class BootImage(unittest.TestCase):
    def test_fit_has_cater_entry_and_verified_device_tree(self):
        tree = fit.flatten(("", {"model": fit.string("Milk-V DuoS")}, []))
        code = bytes(range(256)) * 3
        blob = pack.package(code, tree)
        nodes = fit.properties(blob)
        self.assertEqual(nodes["/configurations"]["default"], fit.string(pack.CONFIG))
        self.assertEqual(nodes["/configurations/" + pack.CONFIG]["kernel"], fit.string("kernel-1"))
        self.assertEqual(pack.board_tree(blob), tree)
        kernel = nodes["/images/kernel-1"]
        self.assertEqual(kernel["entry"], fit.cells(0, 0x80200000))
        self.assertEqual(kernel["load"], kernel["entry"])
        self.assertEqual(lzma.decompress(kernel["data"]), code)
        self.assertEqual(hashlib.sha256(kernel["data"]).digest(),
                         nodes["/images/kernel-1/hash-1"]["value"])

    def test_rejects_damaged_or_foreign_firmware(self):
        tree = fit.flatten(("", {"model": fit.string("Milk-V DuoS")}, []))
        blob = pack.package(b"kernel", tree)
        with self.assertRaises(ValueError):
            pack.board_tree(blob[:-1])
        with self.assertRaisesRegex(ValueError, "SHA-256 hash"):
            pack.board_tree(blob.replace(tree, tree[:-1] + b"!"))
        with self.assertRaisesRegex(ValueError, "board model"):
            pack.board_tree(pack.package(b"kernel", tree.replace(b"DuoS", b"DuoX")))
        with self.assertRaisesRegex(ValueError, "ReleaseSmall"):
            pack.package(b"", tree)

    def test_cli_keeps_inputs_separate_and_builds_a_reproducible_image(self):
        with tempfile.TemporaryDirectory() as tmp:
            kernel, stock, output = (Path(tmp) / name for name in ("cater.bin", "vendor.sd", "boot.sd"))
            tree = fit.flatten(("", {"model": fit.string("Milk-V DuoS")}, []))
            original = pack.package(b"vendor kernel", tree)
            stock.write_bytes(original)
            kernel.write_bytes(b"Cater")
            args = [str(kernel), str(stock)]
            for source in args:
                with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
                    pack.main(args + [source])
                self.assertEqual(exc.exception.code, 2)
            with redirect_stdout(io.StringIO()):
                pack.main(args + [str(output)])
            self.assertEqual(stock.read_bytes(), original)
            self.assertEqual(kernel.read_bytes(), b"Cater")
            self.assertEqual(output.read_bytes(), pack.package(b"Cater", tree))
