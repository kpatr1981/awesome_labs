#!/usr/bin/env python3
"""scan_model.py FILE: is this model file safe to unpickle?

Exit 0 = safe, 1 = it imports something outside the allow-list (printed), 2 = can't tell.
"""
import io
import pickletools
import sys
import zipfile

ALLOWED = {("collections", "OrderedDict"), ("array", "array"), ("array", "_array_reconstructor")}


def pickles(data):
    if data[:2] == b"PK":
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            return [z.read(n) for n in z.namelist() if n.endswith(".pkl")]
    return [data]


def imports(data):
    for op, arg, pos in pickletools.genops(io.BytesIO(data)):
        if op.name == "GLOBAL":
            yield tuple(arg.split(" ", 1))


def main(path):
    try:
        data = open(path, "rb").read()
        bad = [f"{m}.{n}" for p in pickles(data) for m, n in imports(p) if (m, n) not in ALLOWED]
    except Exception as e:
        print(f"{path}: can't scan: {e}")
        return 2
    for b in bad:
        print(f"{path}: imports {b}")
    return 1 if bad else 0


sys.exit(main(sys.argv[1]))
