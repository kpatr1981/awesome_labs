#!/usr/bin/env python3
"""pre-receive: refuse any push that adds a secret anywhere in the new commits.

A line ending in "secret-scan: allow" is accepted (test fixtures). Runs on the server, so
`git push --no-verify` can't skip it.
"""
import re
import subprocess
import sys

PATTERNS = [("an AWS access key", re.compile(r"AKIA[0-9A-Z]{16}")),
            ("a private key", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----")),
            ("a GitHub token", re.compile(r"gh[pousr]_[A-Za-z0-9]{36}"))]
ALLOW = "secret-scan: allow"
ZERO = "0" * 40


def git(*a):
    return subprocess.run(["git", *a], capture_output=True, text=True, check=True).stdout


bad = []
for line in sys.stdin:
    old, new, ref = line.split()
    if new == ZERO:                                     # a deletion adds nothing
        continue
    revs = [new, "--not", "--all"] if old == ZERO else [f"{old}..{new}"]
    for c in git("rev-list", *revs).split():
        path = None
        for l in git("show", "--format=", "--unified=0", "--no-color", "--no-ext-diff", c).splitlines():
            if l.startswith("+++ "):
                path = l[6:] if l.startswith("+++ b/") else l[4:]
            elif l.startswith("+") and ALLOW not in l:
                for what, rx in PATTERNS:
                    if rx.search(l):
                        bad.append(f"{ref}: commit {c[:10]} adds {what} to {path}")
if bad:
    print("push rejected: secrets in the pushed commits", file=sys.stderr)
    for b in bad:
        print("  " + b, file=sys.stderr)
    print("Remove them from history (and rotate them), then push again.", file=sys.stderr)
    sys.exit(1)
