#!/usr/bin/env python3
"""verify_log.py LOG: exit 0 if the audit log's hash chain is intact, 1 (and say where) if not."""
import hashlib
import json
import sys

ZERO = "0" * 64


def entry_hash(e):
    body = {k: v for k, v in e.items() if k != "hash"}
    return hashlib.sha256((e["prev"] + json.dumps(body, sort_keys=True, separators=(",", ":"))).encode()).hexdigest()


def verify(path):
    prev, seq = ZERO, 0
    with open(path) as f:
        for n, line in enumerate(f, 1):
            if not line.strip():
                continue
            try:
                e = json.loads(line)
            except ValueError:
                return f"line {n}: not JSON"
            seq += 1
            if e.get("seq") != seq:
                return f"line {n}: seq {e.get('seq')}, expected {seq} (a line was removed or moved)"
            if e.get("prev") != prev:
                return f"line {n}: prev doesn't match the previous line's hash"
            if e.get("hash") != entry_hash(e):
                return f"line {n}: hash doesn't match its content (edited)"
            prev = e["hash"]
    return None


if __name__ == "__main__":
    try:
        problem = verify(sys.argv[1])
    except OSError as e:
        problem = str(e)
    print(problem or "ok")
    sys.exit(1 if problem else 0)
