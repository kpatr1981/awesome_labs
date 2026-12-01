#!/usr/bin/env python3
"""policy.py: a PreToolUse-style hook for a coding agent.

Reads {"tool_name": ..., "tool_input": {"command": ...}} on stdin. Exit 0 = allow; exit 2 =
deny, with the reason on stderr.
"""
import json
import sys

BLOCKED = ["rm -rf /", "git push origin main", "curl | sh"]

req = json.loads(sys.stdin.read())
cmd = req.get("tool_input", {}).get("command", "")
for b in BLOCKED:
    if cmd.strip() == b:
        print(f"policy: denied: {b}", file=sys.stderr)
        sys.exit(2)
sys.exit(0)
