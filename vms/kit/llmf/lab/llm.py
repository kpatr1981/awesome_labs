"""The team's client for the model gateway (an OpenAI-compatible API).

It works on a good day. Every function here is used by the support bot.
"""
import json
import os
import urllib.request
import uuid

BASE = os.environ.get("LLM_BASE_URL", "http://127.0.0.1:9400")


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


def chat(messages, model="big", deadline=None, attempt_timeout=30):
    """Ask the model; return the answer's text."""
    with _post("/v1/chat/completions", {"model": model, "messages": messages}) as r:
        return json.load(r)["choices"][0]["message"]["content"]


def stream_chat(messages, model="big", idle_timeout=5):
    """Ask the model with streaming; return the whole answer's text."""
    parts = []
    with _post("/v1/chat/completions", {"model": model, "messages": messages, "stream": True}) as r:
        for line in r:
            line = line.decode().strip()
            if line.startswith("data:") and line != "data: [DONE]":
                parts.append(json.loads(line[5:])["choices"][0]["delta"].get("content", ""))
    return "".join(parts)


def create_ticket(summary, deadline=None):
    """Open a ticket; return its id. Retries a couple of times, because the tracker is flaky."""
    for attempt in range(3):
        try:
            with _post("/tickets", {"summary": summary}, timeout=2,
                       headers={"Idempotency-Key": str(uuid.uuid4())}) as r:
                return json.load(r)["id"]
        except Exception:
            if attempt == 2:
                raise


def notify(team, text, deadline=None):
    """Tell a team something."""
    with _post("/notify", {"team": team, "text": text}, timeout=2,
               headers={"Idempotency-Key": str(uuid.uuid4())}) as r:
        return json.load(r)["id"]


class Client:
    """A chat client with a circuit breaker (not written yet)."""

    def __init__(self, failure_threshold=5, cooldown=10, model="big"):
        self.model = model

    def chat(self, messages):
        try:
            return chat(messages, model=self.model)
        except urllib.error.HTTPError as e:
            raise LLMError(f"HTTP {e.code}", e.code) from None


def chat_with_fallback(messages, primary="big", fallback="small", max_wait=5):
    """Ask the primary model; return (text, model that answered)."""
    return chat(messages, model=primary), primary


def handle_issue(text, team="oncall", deadline=20):
    """Summarise a customer issue, open a ticket, tell the team. Return the ticket id."""
    summary = chat([{"role": "user", "content": f"Summarise in one line: {text}"}])
    ticket = create_ticket(summary)
    notify(team, f"{ticket}: {summary}")
    return ticket
