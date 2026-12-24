"""Host-only checks for the FIT helpers without any vendor firmware."""

import unittest

from . import fit


class Fit(unittest.TestCase):
    def test_rejects_truncated_headers_and_duplicate_nodes(self):
        for blob in (b"", bytes(39), bytes(40)):
            with self.assertRaises(ValueError):
                fit.properties(blob)
        node = ("same", {}, [])
        with self.assertRaisesRegex(ValueError, "FDT node"):
            fit.properties(fit.flatten(("", {}, [node, node])))

    def test_hash_must_belong_to_the_requested_image(self):
        image = fit.image("first", {}, b"bytes")
        nodes = fit.properties(fit.flatten(("", {}, [("images", {}, [image])])))
        self.assertEqual(fit.verified_data(nodes, "first"), b"bytes")
        nodes["/images/second"] = {"data": b"bytes"}
        nodes["/images/second/hash-child/hash-1"] = nodes["/images/first/hash-1"]
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            fit.verified_data(nodes, "second")
        with self.assertRaisesRegex(ValueError, "Missing inline"):
            fit.verified_data(nodes, "other")
