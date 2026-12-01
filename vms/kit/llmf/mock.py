"""A misbehaving OpenAI-compatible upstream for the "When LLM APIs fail" labs (stdlib only).

  python3 mock.py PORT CONFIG LOG

CONFIG is JSON, re-read on every request, so a test can change behaviour between calls:

  {"epoch": "a1b2",                       a new value resets the counters and stored keys
   "answer": "The quick brown fox ...",   what the model says
   "chat": ["429:2", "503", "ok"],         behaviour of successive chat requests, then "ok"
   "chat": {"big": [...], "small": [...]}, ... or one list per model
   "tickets": ["slow_ok:5", "ok"],
   "notify": ["500", "ok"]}

Chat behaviours:
  ok                       a normal answer (JSON, or server-sent events when "stream": true)
  429 | 429:SECS           rate limited, with Retry-After: SECS when given
  400 | 401 | 404          the caller's fault: retrying won't help
  500 | 502 | 503          the server's fault
  hang:SECS                say nothing for SECS seconds, then answer
  slow_first:SECS          the same, meant for streams: the first token comes late
  cut:N                    stream N chunks, then drop the connection (no [DONE])
  stall:N:SECS             stream N chunks, go quiet for SECS seconds, then finish

Tool behaviours (POST /tickets {summary}, POST /notify {team, text}; Idempotency-Key header):
  ok                       do it, answer 201 {"id": ...}
  500 | 503                fail without doing anything
  slow_ok:SECS             do it, then wait SECS seconds before answering (the caller times out)
  fail_after               do it, then answer 500 anyway
A repeated Idempotency-Key gets the first answer again (200) and does nothing.

Every request appends one JSON line to LOG:
  {"t", "epoch", "route", "model", "stream", "key", "do", "status", "effect", "id"}
"""
import json
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, CONFIG, LOG = int(sys.argv[1]), sys.argv[2], sys.argv[3]
DEFAULT_ANSWER = "The quick brown fox jumps over the lazy dog."
lock = threading.Lock()
state = {"epoch": None, "n": {}, "keys": {}, "seq": 1000}


def config():
    try:
        with open(CONFIG) as f:
            return json.load(f)
    except Exception:
        return {}


def take(c, route, model=None):
    """The next scripted behaviour for this route (and model), and the epoch it belongs to."""
    with lock:
        if c.get("epoch") != state["epoch"]:
            state.update(epoch=c.get("epoch"), n={}, keys={}, seq=1000)
        script, k = c.get(route, []), route
        if isinstance(script, dict):
            script, k = script.get(model, []), f"{route}:{model}"
        i = state["n"].get(k, 0)
        state["n"][k] = i + 1
        return (script[i] if i < len(script) else "ok"), state["epoch"]


def log(rec):
    rec["t"] = round(time.monotonic(), 3)      # gaps only: a clock that never jumps
    with lock, open(LOG, "a") as f:
        f.write(json.dumps(rec) + "\n")


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def send_json(self, code, obj, headers=None):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def drop(self):
        """Close the connection abruptly, mid-response."""
        self.close_connection = True
        try:
            self.wfile.flush()
            self.connection.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def do_GET(self):
        if self.path == "/health":
            return self.send_json(200, {"ok": True})
        self.send_json(404, {"error": {"message": "not found"}})

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            body = {}
        try:
            if self.path == "/v1/chat/completions":
                self.chat(body)
            elif self.path in ("/tickets", "/notify"):
                self.tool(self.path[1:], body)
            else:
                self.send_json(404, {"error": {"message": "not found"}})
        except (BrokenPipeError, ConnectionResetError):
            pass

    # ---- chat ----
    def chat(self, body):
        c = config()
        model, stream = body.get("model"), bool(body.get("stream"))
        beh, ep = take(c, "chat", model)
        kind, _, arg = beh.partition(":")
        rec = {"epoch": ep, "route": "chat", "model": model, "stream": stream,
               "key": self.headers.get("Idempotency-Key"), "do": beh, "effect": False}
        answer = c.get("answer", DEFAULT_ANSWER)
        if kind == "429":
            log({**rec, "status": 429})
            return self.send_json(429, {"error": {"type": "rate_limit_exceeded", "message": "slow down"}},
                                  {"Retry-After": arg} if arg else None)
        if kind in ("400", "401", "404", "500", "502", "503"):
            log({**rec, "status": int(kind)})
            msg = {"400": "context_length_exceeded", "401": "invalid_api_key", "404": "model_not_found"}.get(kind, "upstream error")
            return self.send_json(int(kind), {"error": {"type": msg, "message": msg}})
        log({**rec, "status": 200})
        if kind in ("hang", "slow_first"):
            time.sleep(float(arg or 30))
        words = [w + " " for w in answer.split(" ")]
        words[-1] = words[-1].rstrip()
        if not stream:
            out = json.dumps({"id": "chatcmpl-lab", "object": "chat.completion", "model": model,
                              "choices": [{"index": 0, "message": {"role": "assistant", "content": answer},
                                           "finish_reason": "stop"}]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            if kind == "cut":
                self.wfile.write(out[: len(out) // 3])
                return self.drop()
            return self.wfile.write(out)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        cut = int(arg) if kind == "cut" else None
        stall_at, stall_for = None, 0.0
        if kind == "stall":
            a, _, b = arg.partition(":")
            stall_at, stall_for = int(a), float(b or 30)
        for i, w in enumerate(words):
            if cut is not None and i == cut:
                return self.drop()
            if stall_at is not None and i == stall_at:
                time.sleep(stall_for)
            chunk = {"id": "chatcmpl-lab", "object": "chat.completion.chunk", "model": model,
                     "choices": [{"index": 0, "delta": {"content": w}, "finish_reason": None}]}
            self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
            self.wfile.flush()
            time.sleep(0.05)
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()

    # ---- side-effecting tools ----
    def tool(self, route, body):
        c = config()
        beh, ep = take(c, route)
        kind, _, arg = beh.partition(":")
        key = self.headers.get("Idempotency-Key")
        rec = {"epoch": ep, "route": route, "model": None, "stream": False, "key": key, "do": beh}
        if kind in ("500", "503"):
            log({**rec, "status": int(kind), "effect": False, "id": None})
            return self.send_json(int(kind), {"error": {"message": "unavailable"}})
        with lock:
            prior = state["keys"].get((route, key)) if key else None
            if prior is None:
                state["seq"] += 1
                prior = {"id": f"{'T' if route == 'tickets' else 'N'}-{state['seq']}", **{k: body.get(k) for k in ("summary", "team", "text") if k in body}}
                if key:
                    state["keys"][(route, key)] = prior
                effect = True
            else:
                effect = False
        if not effect:
            log({**rec, "status": 200, "effect": False, "id": prior["id"]})
            return self.send_json(200, prior)
        if kind == "fail_after":
            log({**rec, "status": 500, "effect": True, "id": prior["id"]})
            return self.send_json(500, {"error": {"message": "internal error"}})
        log({**rec, "status": 201, "effect": True, "id": prior["id"]})
        if kind == "slow_ok":
            time.sleep(float(arg or 5))
        self.send_json(201, prior)


ThreadingHTTPServer.daemon_threads = True
ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
