#!/usr/bin/env python3
"""agent-exec CMD: check one agent command against the policy, log it either way, and run it\nin the sandbox container kl-agent only if it was allowed.

Each line of the audit log is JSON with seq, ts, cmd, decision, reason, exit and prev, plus
hash = sha256(prev + canonical JSON of the line without "hash"). Exit status: the command's,
or 126 when the policy denied it.
"""
import datetime
import fcntl
import hashlib
import json
import os
import subprocess
import sys

POLICY = os.environ.get("AGENT_POLICY", "/lab/policy.py")
LOG = os.environ.get("AGENT_LOG", "/lab/audit/log.jsonl")
WORKDIR = os.environ.get("AGENT_WORKDIR", "/lab/project")
ZERO = "0" * 64


def entry_hash(e):
    body = {k: v for k, v in e.items() if k != "hash"}
    return hashlib.sha256((e["prev"] + json.dumps(body, sort_keys=True, separators=(",", ":"))).encode()).hexdigest()


def run(cmd):
    """Run an allowed command inside the sandbox; return its exit status."""
    return subprocess.run(["docker", "exec", "-i", "kl-agent", "sh", "-c", cmd]).returncode


def main(cmd):
    req = json.dumps({"tool_name": "Bash", "tool_input": {"command": cmd}})
    p = subprocess.run(["python3", POLICY], input=req, capture_output=True, text=True)
    decision = "allow" if p.returncode == 0 else "deny"
    reason = p.stderr.strip() if decision == "deny" else ""
    code = run(cmd) if decision == "allow" else None
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    with open(LOG, "a+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)                     # one writer at a time
        f.seek(0)
        lines = [l for l in f.read().splitlines() if l.strip()]
        last = json.loads(lines[-1]) if lines else None
        e = {"seq": (last["seq"] + 1) if last else 1,
             "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
             "cmd": cmd, "decision": decision, "reason": reason, "exit": code,
             "prev": last["hash"] if last else ZERO}
        e["hash"] = entry_hash(e)
        f.seek(0, 2)
        f.write(json.dumps(e, sort_keys=True) + "\n")
    if decision == "deny":
        print(reason, file=sys.stderr)
        return 126
    return code


if __name__ == "__main__":
    sys.exit(main(" ".join(sys.argv[1:])))
