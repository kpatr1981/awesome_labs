"""llm-mock: script the misbehaving LLM upstream on http://127.0.0.1:9400.

  llm-mock chat 429:2 503 ok          the next chat requests answer like this, then "ok"
  llm-mock chat big=503,503 small=ok  one script per model
  llm-mock tickets slow_ok:5 ok       the same for POST /tickets (and notify for /notify)
  llm-mock answer "Some text."        what the model says
  llm-mock reset                      everything answers "ok" again
  llm-mock log                        the requests since the last change, one per line
  llm-mock help                       the behaviours you can use

Every change starts a new epoch: counters and stored idempotency keys start over.
"""
import json
import os
import sys
import time
import uuid

DIR = "/var/lib/kubelab/llmf"
CONFIG, LOG = DIR + "/config.json", DIR + "/calls.jsonl"


def load():
    try:
        with open(CONFIG) as f:
            return json.load(f)
    except Exception:
        return {}


def save(c):
    c["epoch"] = uuid.uuid4().hex[:8]
    tmp = CONFIG + f".{os.getpid()}"
    with open(tmp, "w") as f:
        json.dump(c, f)
    os.replace(tmp, CONFIG)


def main(a):
    if not a or a[0] in ("-h", "--help", "help"):
        print(__doc__)
        mock = os.path.join(os.path.dirname(os.path.abspath(__file__)), "mock.py")
        with open(mock) as f:
            doc = f.read().split('"""')[1]
        print(doc[doc.index("Chat behaviours"):doc.index("Every request")])
        return
    c = load()
    cmd, rest = a[0], a[1:]
    if cmd in ("chat", "tickets", "notify"):
        if rest and all("=" in x for x in rest):
            c[cmd] = {m: s.split(",") if s else [] for m, s in (x.split("=", 1) for x in rest)}
        else:
            c[cmd] = rest
        save(c)
    elif cmd == "answer":
        c["answer"] = " ".join(rest)
        save(c)
    elif cmd == "reset":
        save({})
    elif cmd == "log":
        ep = c.get("epoch")
        try:
            lines = open(LOG).read().splitlines()
        except FileNotFoundError:
            lines = []
        t0 = None
        for line in lines:
            r = json.loads(line)
            if r.get("epoch") != ep:
                continue
            t0 = t0 or r["t"]
            extra = f" model={r['model']}" if r.get("model") else ""
            extra += " stream" if r.get("stream") else ""
            extra += f" key={r['key'][:8]}" if r.get("key") else ""
            extra += f" effect id={r['id']}" if r.get("effect") else ""
            print(f"+{r['t'] - t0:6.2f}s {r['route']:7} {r['do']:12} -> {r['status']}{extra}")
    else:
        sys.exit(f"llm-mock: unknown command {cmd!r} (try llm-mock help)")


main(sys.argv[1:])
