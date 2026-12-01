#!/usr/bin/env python3
"""check_models.py CONFIG: are the models this app uses ones we vetted? Exit 0 yes, 1 no."""
import json
import sys

reg = {m["id"] for m in json.load(open("/lab/registry.json"))}
bad = [m for m in json.load(open(sys.argv[1]))["models"].values() if m not in reg]
for m in bad:
    print(f"{m}: not in the registry")
sys.exit(1 if bad else 0)
