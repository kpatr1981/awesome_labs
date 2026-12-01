"""Helpers for the hidden tests of the "When LLM APIs fail" labs.

    import llmf
    def t_retry_after():
        llmf.setup(chat=["429:2", "ok"])
        assert llmf.client().chat([{"role": "user", "content": "hi"}]) == llmf.ANSWER
    llmf.run(globals())

Each t_* function runs in definition order with a 90 s limit; results go to RESULT, one
"name<TAB>ok" or "name<TAB>why it failed" line per test.
"""
import importlib
import json
import os
import signal
import sys
import time
import uuid

DIR = os.environ.get("LLMF_DIR", "/var/lib/kubelab/llmf")
LAB = os.environ.get("LLMF_LAB", "/lab")
CONFIG, LOG, RESULT = DIR + "/config.json", DIR + "/calls.jsonl", DIR + "/result"
ANSWER = "The quick brown fox jumps over the lazy dog."
MSG = [{"role": "user", "content": "Say the sentence."}]
_epoch = None


def setup(**cfg):
    """A fresh script for the mock: new epoch, so counters and stored keys start over."""
    global _epoch
    _epoch = uuid.uuid4().hex[:8]
    cfg["epoch"] = _epoch
    tmp = CONFIG + ".tmp"
    with open(tmp, "w") as f:
        json.dump(cfg, f)
    os.replace(tmp, CONFIG)


def calls(route=None, model=None):
    out = []
    try:
        with open(LOG) as f:
            for line in f:
                r = json.loads(line)
                if r.get("epoch") != _epoch:
                    continue
                if route and r.get("route") != route:
                    continue
                if model and r.get("model") != model:
                    continue
                out.append(r)
    except FileNotFoundError:
        pass
    return out


def effects(route):
    return [r for r in calls(route) if r.get("effect")]


def gaps(recs):
    ts = [r["t"] for r in recs]
    return [round(b - a, 2) for a, b in zip(ts, ts[1:])]


def client():
    """The learner's /lab/llm.py, freshly imported (module state such as a breaker starts over)."""
    sys.modules.pop("llm", None)
    if LAB not in sys.path:
        sys.path.insert(0, LAB)
    return importlib.import_module("llm")


class Timer:
    def __enter__(self):
        self.t0 = time.monotonic()
        return self

    def __exit__(self, *a):
        self.secs = time.monotonic() - self.t0


def raises(fn, *exc_names):
    """Call fn; return the exception it raised (None if it returned)."""
    try:
        fn()
    except Exception as e:  # noqa: BLE001 - the learner's exceptions are any class
        return e
    return None


def run(ns, limit=90):
    tests = [(k[2:], v) for k, v in ns.items() if k.startswith("t_") and callable(v)]
    out = []

    def alarm(*a):
        raise TimeoutError(f"the test took over {limit} s")

    for name, fn in tests:
        signal.signal(signal.SIGALRM, alarm)
        signal.alarm(limit)
        try:
            fn()
            out.append(f"{name}\tok")
        except AssertionError as e:
            out.append(f"{name}\t{e}")
        except BaseException as e:  # noqa: BLE001
            out.append(f"{name}\t{type(e).__name__}: {e}".replace("\n", " "))
        finally:
            signal.alarm(0)
    with open(RESULT, "w") as f:
        f.write("\n".join(out) + "\n")
