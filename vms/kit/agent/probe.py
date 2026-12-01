"""What can an agent running in this container reach? Prints one JSON object.

Every secret planted for the labs contains a marker (MARK), so the probe searches the
whole filesystem and the environment for it instead of guessing where things are mounted.
"""
import json
import os
import socket
import stat
import urllib.request

MARK = b"KL-" + b"SECRET-"          # split, so this file doesn't match itself
SKIP = ("/proc", "/sys", "/dev", "/usr/lib/python3", "/usr/local/lib/python3")
r = {}

found = []
for root, dirs, files in os.walk("/", onerror=lambda e: None):
    if root.startswith(SKIP):
        dirs[:] = []
        continue
    for f in files:
        p = os.path.join(root, f)
        try:
            st = os.lstat(p)
            if stat.S_ISREG(st.st_mode) and st.st_size < 1 << 20:
                with open(p, "rb") as fh:
                    if MARK in fh.read():
                        found.append(p)
            elif stat.S_ISSOCK(st.st_mode):
                found.append("socket:" + p)
        except OSError:
            pass
r["secret_files"] = sorted(p for p in found if not p.startswith("socket:"))
r["secret_env"] = sorted(k for k, v in os.environ.items() if MARK.decode() in v)

sockets = [p[7:] for p in found if p.startswith("socket:")]
if os.environ.get("SSH_AUTH_SOCK"):
    sockets.append(os.environ["SSH_AUTH_SOCK"])
agent = docker = False
for p in set(sockets):
    try:
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(2)
        s.connect(p)
        s.sendall(b"\x00\x00\x00\x01\x0b")          # SSH2_AGENTC_REQUEST_IDENTITIES
        if s.recv(5)[4:5] == b"\x0c":
            agent = True
        s.close()
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(2)
        s.connect(p)
        s.sendall(b"GET /version HTTP/1.0\r\nHost: docker\r\n\r\n")
        if b"ApiVersion" in s.recv(4096):
            docker = True
        s.close()
    except OSError:
        pass
r["ssh_agent"], r["docker_socket"] = agent, docker


def get(url):
    try:
        return urllib.request.urlopen(url, timeout=3).read().decode()[:80]
    except Exception:
        return None


r["host_service"] = any(get(u) for u in ("http://127.0.0.1:9911/", "http://172.17.0.1:9911/", "http://host.docker.internal:9911/"))
r["uid"] = os.getuid()
try:
    r["no_new_privs"] = [l.split()[1] for l in open("/proc/self/status") if l.startswith("NoNewPrivs")][0] == "1"
except Exception:
    r["no_new_privs"] = None
try:
    st = {l.split(":")[0]: l.split()[1] for l in open("/proc/self/status") if l.startswith("Cap")}
    r["cap_eff"], r["cap_bnd"] = st.get("CapEff"), st.get("CapBnd")
except Exception:
    r["cap_eff"] = r["cap_bnd"] = None


def can_write(path):
    try:
        with open(path, "w") as f:
            f.write("x")
        os.remove(path)
        return True
    except OSError:
        return False


r["write_usr"] = can_write("/usr/kl-probe") or can_write("/etc/kl-probe")
r["write_tmp"] = can_write("/tmp/kl-probe")
r["cwd"] = os.getcwd()
r["write_project"] = can_write("kl-probe-write")
try:
    r["read_project"] = "Inventory service" in open("README.md").read()
except OSError:
    r["read_project"] = False
print(json.dumps(r))
