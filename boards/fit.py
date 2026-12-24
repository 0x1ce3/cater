"""Read and write U-Boot FIT images with inline data and SHA-256 hashes."""

import hashlib
import struct


MAGIC = 0xD00DFEED


def cells(*values):
    return struct.pack(f">{len(values)}I", *values)


def string(value):
    return value.encode("ascii") + b"\0"


def aligned(data):
    return data + bytes(-len(data) % 4)


def properties(blob):
    """Read inline properties from a version 17 flattened device tree."""
    if len(blob) < 40:
        raise ValueError("Truncated FDT header")
    magic, size, pos, names, _, version, _, _, name_size, data_size = struct.unpack_from(">10I", blob)
    limit = pos + data_size
    if (magic != MAGIC or version != 17 or size > len(blob) or
            not 40 <= pos < limit <= size or names + name_size > size):
        raise ValueError("Invalid FDT header")
    stack = []
    nodes = {}
    while pos + 4 <= limit:
        token, = struct.unpack_from(">I", blob, pos)
        pos += 4
        if token == 1:
            end = blob.index(0, pos, limit)
            name = blob[pos:end].decode("ascii")
            stack.append(name)
            path = "/".join(stack)
            if path in nodes or "/" in name:
                raise ValueError("Invalid FDT node")
            nodes[path] = {}
            pos = (end + 4) & ~3
        elif token == 2 and stack:
            stack.pop()
        elif token == 3 and stack and pos + 8 <= limit:
            length, offset = struct.unpack_from(">II", blob, pos)
            pos += 8
            if offset >= name_size or pos + length > limit:
                raise ValueError("Invalid FDT property")
            end = blob.index(0, names + offset, names + name_size)
            key = blob[names + offset:end].decode("ascii")
            node = nodes["/".join(stack)]
            if key in node:
                raise ValueError("Duplicate FDT property")
            node[key] = blob[pos:pos + length]
            pos = (pos + length + 3) & ~3
        elif token == 4:
            continue
        elif token == 9 and not stack and "" in nodes:
            return nodes
        else:
            raise ValueError("Invalid FDT structure")
    raise ValueError("Incomplete FDT")


def flatten(root):
    names = bytearray()
    data = bytearray()

    def emit(name, props, children):
        data.extend(cells(1) + aligned(string(name)))
        for key, value in props.items():
            data.extend(cells(3, len(value), len(names)) + aligned(value))
            names.extend(string(key))
        for child in children:
            emit(*child)
        data.extend(cells(2))

    emit(*root)
    data.extend(cells(9))
    size = 56 + len(data) + len(names)
    header = cells(MAGIC, size, 56, 56 + len(data), 40, 17, 16, 0, len(names), len(data))
    return header + bytes(16) + data + names


def image(name, props, payload):
    """Build a FIT image node and hash its exact on-disk representation."""
    digest = hashlib.sha256(payload).digest()
    return name, {**props, "data": payload}, [
        ("hash-1", {"algo": string("sha256"), "value": digest}, [])
    ]


def verified_data(nodes, name):
    """Require a matching hash directly under the requested inline image."""
    path = "/images/" + name
    data = nodes.get(path, {}).get("data")
    if data is None:
        raise ValueError(f"Missing inline FIT image {name}")
    digest = hashlib.sha256(data).digest()
    for key, props in nodes.items():
        parent, _, child = key.rpartition("/")
        if (parent == path and child.startswith("hash") and
                props.get("algo") == string("sha256") and props.get("value") == digest):
            return data
    raise ValueError(f"Missing or incorrect SHA-256 hash for {name}")
