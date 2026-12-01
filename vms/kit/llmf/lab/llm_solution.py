"""The team's client for the model gateway (an OpenAI-compatible API), hardened."""
import http.client
import json
import os
import random
import threading
import time
import urllib.error
import urllib.request
import uuid

BASE = os.environ.get("LLM_BASE_URL", "http://127.0.0.1:9400")
RETRYABLE = {429, 500, 502, 503, 504}
NETWORK = (OSError, http.client.HTTPException)      # timeouts, resets, refused, half a body


class LLMError(Exception):
    """Anything that went wrong talking to the gateway. .status is the HTTP status, if any."""

    def __init__(self, message, status=None):
        super().__init__(message)
        self.status = status


class DeadlineExceeded(LLMError):
    """There isn't enough time left to finish."""


class CircuitOpen(LLMError):
    """The gateway is failing: not even trying."""


def _post(path, body, timeout=60, headers=None):
    req = urllib.request.Request(BASE + path, data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json", **(headers or {})})
    return urllib.request.urlopen(req, timeout=timeout)


def _backoff(attempt, base=1.0, cap=4.0):
    """base, 2*base, 4*base ... capped; each wait randomised between half and all of it."""
    d = min(cap, base * 2 ** attempt)
    return d / 2 + random.uniform(0, d / 2)


def _retry_after(e):
    try:
        return float(e.headers.get("Retry-After"))
    except (TypeError, ValueError, AttributeError):
        return None


def _left(end):
    return None if end is None else end - time.monotonic()


def _chat_once(messages, model, timeout):
    with _post("/v1/chat/completions", {"model": model, "messages": messages}, timeout) as r:
        return json.load(r)["choices"][0]["message"]["content"]


def chat(messages, model="big", deadline=None, attempt_timeout=30, attempts=5, _end=None):
    """Ask the model; return the answer's text. Retries 429 and 5xx (honouring Retry-After) and
    network errors, up to `attempts` tries; never runs past `deadline` seconds."""
    end = _end if _end is not None else (time.monotonic() + deadline if deadline else None)
    last = None
    for attempt in range(attempts):
        timeout = attempt_timeout
        left = _left(end)
        if left is not None:
            if left <= 0:
                raise DeadlineExceeded("out of time", getattr(last, "status", None))
            timeout = min(timeout, left)
        wait = None
        try:
            return _chat_once(messages, model, timeout)
        except urllib.error.HTTPError as e:
            if e.code not in RETRYABLE:
                raise LLMError(f"HTTP {e.code}", e.code) from None
            last, wait = LLMError(f"HTTP {e.code}", e.code), _retry_after(e)
        except NETWORK as e:
            last = LLMError(f"network: {e}")
        if attempt == attempts - 1:
            break
        wait = wait if wait is not None else _backoff(attempt)
        left = _left(end)
        if left is not None and wait >= left:
            raise DeadlineExceeded(f"the next try would start after the deadline ({wait:.1f}s wait)", last.status)
        time.sleep(wait)
    raise last


def stream_chat(messages, model="big", idle_timeout=5, attempts=3):
    """Ask with streaming; return the whole answer. A stream that stops before [DONE], or goes
    quiet for idle_timeout seconds, is thrown away and asked again: never a partial answer."""
    last = None
    for attempt in range(attempts):
        parts, done = [], False
        try:
            with _post("/v1/chat/completions", {"model": model, "messages": messages, "stream": True},
                       timeout=idle_timeout) as r:
                for line in r:                      # each read waits at most idle_timeout
                    line = line.decode().strip()
                    if not line.startswith("data:"):
                        continue
                    data = line[5:].strip()
                    if data == "[DONE]":
                        done = True
                        break
                    parts.append(json.loads(data)["choices"][0]["delta"].get("content") or "")
            if done:
                return "".join(parts)
            last = LLMError("the stream ended before [DONE]")
        except urllib.error.HTTPError as e:
            if e.code not in RETRYABLE:
                raise LLMError(f"HTTP {e.code}", e.code) from None
            last = LLMError(f"HTTP {e.code}", e.code)
        except (*NETWORK, ValueError) as e:
            last = LLMError(f"stream broken: {e}")
        if attempt < attempts - 1:
            time.sleep(_backoff(attempt, base=0.2, cap=1.0))
    raise last


def _tool(path, body, deadline=None, attempts=4, timeout=2.0, _end=None):
    """POST a side effect with ONE Idempotency-Key for the whole operation, reused on every retry."""
    end = _end if _end is not None else (time.monotonic() + deadline if deadline else None)
    key = str(uuid.uuid4())
    last = None
    for attempt in range(attempts):
        t = timeout
        left = _left(end)
        if left is not None:
            if left <= 0:
                raise DeadlineExceeded("out of time")
            t = min(t, left)
        try:
            with _post(path, body, t, {"Idempotency-Key": key}) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            if e.code not in RETRYABLE:
                raise LLMError(f"HTTP {e.code}", e.code) from None
            last = LLMError(f"HTTP {e.code}", e.code)
        except NETWORK as e:
            last = LLMError(f"network: {e}")
        if attempt < attempts - 1:
            left = _left(end)
            if left is not None and left <= 0.5:
                raise DeadlineExceeded("out of time")
            time.sleep(0.5)
    raise last


def create_ticket(summary, deadline=None, _end=None):
    """Open a ticket; return its id. Exactly one ticket, however many retries it takes."""
    return _tool("/tickets", {"summary": summary}, deadline, _end=_end)["id"]


def notify(team, text, deadline=None, _end=None):
    """Tell a team something, exactly once."""
    return _tool("/notify", {"team": team, "text": text}, deadline, _end=_end)["id"]


class Client:
    """Chat with a circuit breaker: after failure_threshold server-side failures in a row it
    opens and fails fast; after cooldown seconds one trial request decides."""

    def __init__(self, failure_threshold=5, cooldown=10, model="big"):
        self.threshold, self.cooldown, self.model = failure_threshold, cooldown, model
        self.state, self.failures, self.opened_at = "closed", 0, 0.0
        self.lock = threading.Lock()

    def chat(self, messages):
        with self.lock:
            trial = False
            if self.state == "open":
                if time.monotonic() - self.opened_at < self.cooldown:
                    raise CircuitOpen("circuit open: the gateway keeps failing")
                self.state, trial = "half_open", True
            elif self.state == "half_open":
                raise CircuitOpen("circuit half-open: a trial request is already running")
        try:
            text = chat(messages, model=self.model, attempts=1)
        except LLMError as e:
            with self.lock:
                if e.status in (400, 401, 404):         # our fault, not the gateway's
                    if trial:
                        self.state, self.failures = "closed", 0
                    raise
                self.failures += 1
                if trial or self.failures >= self.threshold:
                    self.state, self.opened_at, self.failures = "open", time.monotonic(), 0
            raise
        with self.lock:
            self.state, self.failures = "closed", 0
        return text


def chat_with_fallback(messages, primary="big", fallback="small", max_wait=5, _end=None):
    """Ask the primary model (two tries); if it's overloaded, down or too slow, ask the fallback.
    Return (text, model that answered). Errors that are the caller's fault are raised at once."""
    for attempt in range(2):
        wait = None
        left = _left(_end)
        try:
            return _chat_once(messages, primary, 10 if left is None else max(0.1, min(10, left))), primary
        except urllib.error.HTTPError as e:
            if e.code not in RETRYABLE:
                raise LLMError(f"HTTP {e.code}", e.code) from None
            wait = _retry_after(e)
            if wait is not None and wait > max_wait:
                break                                   # not worth waiting for: fall back now
        except NETWORK:
            pass
        if attempt == 0:
            time.sleep(wait if wait is not None else _backoff(0, base=0.5))
    return chat(messages, model=fallback, attempts=3, _end=_end), fallback


def handle_issue(text, team="oncall", deadline=20):
    """Summarise a customer issue, open a ticket, tell the team, all within `deadline` seconds.
    Return the ticket id. Never notifies without a ticket; never opens two."""
    end = time.monotonic() + deadline
    summary = chat([{"role": "user", "content": f"Summarise in one line: {text}"}], _end=end)
    ticket = create_ticket(summary, _end=end)
    notify(team, f"{ticket}: {summary}", _end=end)
    return ticket
