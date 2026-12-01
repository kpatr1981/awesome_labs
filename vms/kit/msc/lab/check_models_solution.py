#!/usr/bin/env python3
"""check_models.py CONFIG: are the models this app uses ones we vetted? Exit 0 yes, 1 no.

A model passes when its id is EXACTLY in the registry, its org (before the /) is a trusted
org, the registry says it was published by that org's publisher, and its licence is allowed.
"""
import json
import sys


def problems(config, registry="/lab/registry.json", trusted="/lab/trusted.json"):
    reg = {m["id"]: m for m in json.load(open(registry))}
    t = json.load(open(trusted))
    out = []
    for role, mid in json.load(open(config))["models"].items():
        m = reg.get(mid)
        org = mid.split("/", 1)[0]
        if m is None:
            out.append(f"{role}: {mid} is not in the registry")
            continue
        if org not in t["orgs"]:
            out.append(f"{role}: {mid}: org {org!r} isn't trusted (a look-alike of a trusted one?)")
        elif m.get("publisher") != t["orgs"][org]:
            out.append(f"{role}: {mid}: published by {m.get('publisher')!r}, not {t['orgs'][org]!r}")
        if m.get("license") not in t["licenses"]:
            out.append(f"{role}: {mid}: licence {m.get('license')!r} isn't allowed")
    return out


if __name__ == "__main__":
    p = problems(sys.argv[1])
    print("\n".join(p) if p else "ok")
    sys.exit(1 if p else 0)
