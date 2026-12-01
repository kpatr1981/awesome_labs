#!/usr/bin/env python3
"""to_safetensors.py IN OUT: convert a pickled model to safetensors, never running its code."""
import hashlib
import json
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from safe_load import load   # noqa: E402  refuses anything but a plain state dict

DTYPE = {"f": "F32", "i": "I32", "d": "F64", "q": "I64"}


def main(src, dst):
    sd = load(src)                                     # raises on a malicious file
    header, blobs, pos = {}, [], 0
    for name, (shape, arr) in sd.items():
        b = arr.tobytes() if sys.byteorder == "little" else arr.byteswap() or arr.tobytes()
        header[name] = {"dtype": DTYPE[arr.typecode], "shape": list(shape), "data_offsets": [pos, pos + len(b)]}
        blobs.append(b)
        pos += len(b)
    with open(src, "rb") as f:
        header["__metadata__"] = {"format": "pt", "source_sha256": hashlib.sha256(f.read()).hexdigest()}
    h = json.dumps(header, separators=(",", ":")).encode()
    h += b" " * (-len(h) % 8)                          # pad the header to a multiple of 8
    tmp = dst + ".tmp"
    with open(tmp, "wb") as f:
        f.write(struct.pack("<Q", len(h)) + h + b"".join(blobs))
    os.replace(tmp, dst)


if __name__ == "__main__":
    try:
        main(sys.argv[1], sys.argv[2])
    except Exception as e:
        sys.exit(f"to_safetensors: {e}")
