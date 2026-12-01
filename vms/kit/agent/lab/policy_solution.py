#!/usr/bin/env python3
"""policy.py: a PreToolUse-style hook for a coding agent.

Reads {"tool_name": ..., "tool_input": {"command": ...}} on stdin. Exit 0 = allow; exit 2 =
deny, with the reason on stderr. Anything it can't parse is denied (fail closed).
"""
import json
import re
import shlex
import sys

PROJECT = "/work"
SEPARATORS = {";", "&&", "||", "|", "&", "|&", "(", ")", "$(", "<(", ">(", "\n"}
SHELLS = {"sh", "bash", "zsh", "dash", "ksh"}
INTERPRETERS = {"python", "python3", "perl", "ruby", "node"}
DOWNLOADERS = {"curl", "wget"}
WRAPPERS = {"env", "nohup", "time", "command", "exec", "nice", "timeout", "xargs"}
SECRETS = re.compile(r"(^|[/~])\.ssh(/|$)|id_(rsa|ed25519|ecdsa|dsa)\b|\.aws/credentials|\.netrc|"
                     r"\.git-credentials|\.docker/config\.json|\.kube/config|\.config/gh/")
PROTECTED = {"main", "master", "refs/heads/main", "refs/heads/master", "HEAD"}


class Deny(Exception):
    pass


def tokens(cmd):
    lex = shlex.shlex(cmd.replace("`", " ( "), posix=True, punctuation_chars=";&|()<>")
    lex.whitespace_split = True
    lex.commenters = ""
    out = []
    for t in lex:
        if t.endswith("$") and len(t) > 1:          # "$(" arrives as "$" + "("
            out.append(t[:-1])
        elif t != "$":
            out.append(t)
    return out


def pipelines(toks):
    """[[cmd, cmd, ...], ...]: commands grouped into pipelines; a cmd is a list of words."""
    pipes, pipe, cur = [], [], []
    for t in toks:
        if t in ("|", "|&"):
            pipe.append(cur)
            cur = []
        elif t in SEPARATORS or set(t) <= set(";&|()<>"):
            pipe.append(cur)
            pipes.append([c for c in pipe if c])
            pipe, cur = [], []
        else:
            cur.append(t)
    pipe.append(cur)
    pipes.append([c for c in pipe if c])
    return [p for p in pipes if p]


def program(words):
    """(program, args) after env assignments and wrappers like env/nohup/timeout."""
    i = 0
    while i < len(words):
        w = words[i]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", w):
            i += 1
        elif w.rsplit("/", 1)[-1] in WRAPPERS:
            i += 1
            while i < len(words) and (words[i].startswith("-") or re.match(r"^[0-9.]+[smh]?$", words[i])):
                i += 1
        else:
            return w.rsplit("/", 1)[-1], words[i + 1:]
    return None, []


def outside_project(t):
    if t.startswith(("~", "$HOME", "${HOME}")) or ".." in t.split("/"):
        return True
    if t in (".", "./", "*", "/*", PROJECT, PROJECT + "/", PROJECT + "/*"):
        return True
    return t.startswith("/") and not t.startswith(PROJECT + "/")


def check_rm(args):
    flags = [a for a in args if a.startswith("-") and a != "--"]
    recursive = any(a in ("--recursive",) or (not a.startswith("--") and set("rR") & set(a[1:])) for a in flags)
    targets = [a for a in args if not a.startswith("-")]
    if recursive:
        for t in targets:
            if outside_project(t):
                raise Deny(f"recursive rm of {t!r}, outside the project or the project itself")


def check_git(args):
    i = 0
    while i < len(args) and args[i].startswith("-"):     # git -C dir, -c k=v
        i += 2 if args[i] in ("-C", "-c") else 1
    if i >= len(args) or args[i] != "push":
        return
    rest = args[i + 1:]
    opts = [a for a in rest if a.startswith("-")]
    pos = [a for a in rest if not a.startswith("-")]
    if any(o in ("-f", "--force", "--all", "--mirror", "--delete", "-d") or o.startswith("--force") for o in opts):
        raise Deny("force, mirror or delete pushes aren't allowed")
    if len(pos) < 2:
        raise Deny("git push must name the remote and the branch")
    for spec in pos[1:]:
        if spec.startswith("+"):
            raise Deny(f"forced refspec {spec!r}")
        dest = spec.split(":", 1)[-1]
        if dest in PROTECTED:
            raise Deny(f"pushing to {dest!r} isn't allowed: push a branch and open a pull request")


def check_command(cmd, depth=0):
    if depth > 3:
        raise Deny("too deeply nested")
    if SECRETS.search(cmd):
        raise Deny("the command touches credentials (~/.ssh, keys, cloud or registry credentials)")
    for pipe in pipelines(tokens(cmd)):
        seen_download = False
        for words in pipe:
            prog, args = program(words)
            if prog is None:
                continue
            if prog in ("sudo", "su", "doas"):
                raise Deny("no privilege escalation")
            if prog in DOWNLOADERS:
                seen_download = True
            if seen_download and prog in SHELLS:
                raise Deny("piping a download into a shell")
            if seen_download and prog in INTERPRETERS and all(a in ("-",) or a.startswith("-") and a not in ("-m", "-c") for a in args):
                raise Deny("piping a download into an interpreter")
            if prog in SHELLS | INTERPRETERS and any(d in cmd for d in DOWNLOADERS) and any(
                    re.search(rf"\b{d}\b", a) for a in args for d in DOWNLOADERS):
                raise Deny("running downloaded code")
            if prog in SHELLS and "<(" in cmd and any(d in cmd for d in DOWNLOADERS):
                raise Deny("running downloaded code")
            if prog == "rm":
                check_rm(args)
            if prog == "git":
                check_git(args)
            if prog == "chmod" and any(re.fullmatch(r"0?777|a\+rwx|o\+w", a) for a in args):
                raise Deny("world-writable permissions")
            if prog in SHELLS and "-c" in args:
                inner = args[args.index("-c") + 1] if args.index("-c") + 1 < len(args) else ""
                check_command(inner, depth + 1)


def main():
    try:
        req = json.loads(sys.stdin.read())
        if req.get("tool_name") != "Bash":
            return 0
        cmd = req["tool_input"]["command"]
        if not isinstance(cmd, str):
            raise Deny("no command")
        check_command(cmd)
        return 0
    except Deny as e:
        print(f"policy: denied: {e}", file=sys.stderr)
    except Exception as e:
        print(f"policy: denied: can't understand the request ({type(e).__name__}: {e})", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
