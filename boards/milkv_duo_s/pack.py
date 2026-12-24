"""Package the direct Cater image with the board's own Duo S device tree.

Only reads ordinary input files. No firmware or disk is modified in place.
"""

import argparse
import hashlib
import lzma
from pathlib import Path

from ..fit import cells, flatten, image, properties, string, verified_data


CONFIG = "config-sg2000_milkv_duos_musl_riscv64_sd"
FDT = "fdt-sg2000_milkv_duos_musl_riscv64_sd"
LOAD = 0x80200000


def board_tree(stock):
    """Select the tree referenced by the firmware's microSD boot command."""
    nodes = properties(stock)
    config = nodes.get("/configurations/" + CONFIG, {})
    if config.get("fdt") != string(FDT):
        raise ValueError("Unexpected Duo S configuration")
    tree = verified_data(nodes, FDT)
    if properties(tree)[""].get("model") != string("Milk-V DuoS"):
        raise ValueError("Unexpected board model")
    return tree


def package(kernel, tree):
    """Reproduce the configuration selected by the board's sdboot command."""
    if not 0 < len(kernel) <= 8 * 1024 * 1024:
        raise ValueError("Use a ReleaseSmall kernel within the bootm size limit")
    compressed = lzma.compress(kernel, format=lzma.FORMAT_ALONE, preset=6)

    # U-Boot selects its RISC-V hart ID + DTB calling convention by OS tag.
    code = image("kernel-1", {
        "description": string("Cater Kernel"), "type": string("kernel"),
        "os": string("linux"), "compression": string("lzma"),
        "load": cells(0, LOAD), "entry": cells(0, LOAD), "arch": string("riscv"),
    }, compressed)
    hardware = image(FDT, {
        "description": string("Milk-V Duo S"), "type": string("flat_dt"),
        "compression": string("none"), "arch": string("riscv"),
    }, tree)
    config = (CONFIG, {"description": string("Cater on Milk-V Duo S"),
                       "kernel": string("kernel-1"), "fdt": string(FDT)}, [])
    return flatten(("", {"timestamp": cells(0), "description": string("Cater"),
                         "#address-cells": cells(2)}, [
        ("images", {}, [code, hardware]),
        ("configurations", {"default": string(CONFIG)}, [config]),
    ]))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", type=Path, help="Raw Cater SBI binary")
    parser.add_argument("stock", type=Path, help="Duo S RISC-V boot.sd with a hashed DTB")
    parser.add_argument("output", type=Path, help="New local boot.sd file")
    args = parser.parse_args(argv)
    try:
        if args.output.exists() and any(args.output.samefile(p) for p in (args.stock, args.kernel)):
            parser.error("Use a separate output file")
        kernel = args.kernel.read_bytes()
        tree = board_tree(args.stock.read_bytes())
        fit = package(kernel, tree)
        packed = verified_data(properties(fit), "kernel-1")
        if board_tree(fit) != tree or lzma.decompress(packed, format=lzma.FORMAT_ALONE) != kernel:
            raise ValueError("FIT round trip failed")
        args.output.write_bytes(fit)
    except (OSError, ValueError, lzma.LZMAError) as exc:
        parser.error(str(exc))
    print(f"{args.output}  {len(fit)} bytes  SHA256 {hashlib.sha256(fit).hexdigest()}")


if __name__ == "__main__":
    main()
