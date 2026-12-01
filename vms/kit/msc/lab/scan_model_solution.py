#!/usr/bin/env python3
"""scan_model.py FILE: is this model file safe to unpickle? It never unpickles anything.

Exit 0 = safe, 1 = it imports something outside the allow-list (printed), 2 = can't tell.
"""
import io
import pickletools
import sys
import zipfile

ALLOWED = {("collections", "OrderedDict"), ("array", "array"), ("array", "_array_reconstructor")}
STRINGS = {"SHORT_BINUNICODE", "BINUNICODE", "BINUNICODE8", "UNICODE",
           "SHORT_BINSTRING", "BINSTRING", "STRING", "SHORT_BINBYTES", "BINBYTES"}
NO_PUSH = {"MEMOIZE", "PUT", "BINPUT", "LONG_BINPUT", "FRAME", "PROTO", "STOP", "POP", "POP_MARK"}


def pickles(data):
    """Every pickle in the file: the file itself, or each .pkl inside a torch-style zip."""
    if data[:2] == b"PK":
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            return [(n, z.read(n)) for n in z.namelist() if n.endswith(".pkl")]
    return [("", data)]


def imports(data):
    """(module, name) of every import the pickle would do. None means "computed: can't tell"."""
    found, memo, recent = [], {}, []
    for op, arg, _ in pickletools.genops(io.BytesIO(data)):
        n = op.name
        if n in ("GLOBAL", "INST"):                      # 'module name' inline (protocol 0-3)
            found.append(tuple(arg.split(" ", 1)))
        elif n == "STACK_GLOBAL":                         # module and name from the stack (4+)
            m, a = (recent[-2], recent[-1]) if len(recent) >= 2 else (None, None)
            found.append((m, a) if isinstance(m, str) and isinstance(a, str) else (None, None))
        elif n.startswith("EXT"):                         # copyreg extension registry
            found.append((None, None))
        if n == "MEMOIZE":
            memo[len(memo)] = recent[-1] if recent else None
        elif n in ("PUT", "BINPUT", "LONG_BINPUT"):
            memo[arg] = recent[-1] if recent else None
        if n in STRINGS:
            recent.append(arg.decode("latin-1") if isinstance(arg, bytes) else arg)
        elif n in ("GET", "BINGET", "LONG_BINGET"):
            recent.append(memo.get(arg))
        elif n not in NO_PUSH:
            recent.append(None)
    return found


def main(path):
    bad, problem = [], None
    try:
        with open(path, "rb") as f:
            data = f.read()
        parts = pickles(data)
        if not parts:
            problem = "no pickle inside"
        for name, p in parts:
            try:
                for m, a in imports(p):
                    if (m, a) not in ALLOWED:
                        bad.append(f"{name + ': ' if name else ''}{m}.{a}" if m else f"{name + ': ' if name else ''}an import computed at load time")
            except Exception as e:                        # truncated or not a pickle
                problem = f"{name or path}: {e}"
    except Exception as e:
        problem = str(e)
    for b in bad:
        print(f"{path}: imports {b}")
    if bad:
        return 1
    if problem:
        print(f"{path}: can't scan: {problem}")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
