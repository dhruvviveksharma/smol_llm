#!/usr/bin/env python3
"""Tiny fake OpenAI-compatible server for dry-running the harness.

Streams a canned reply word by word, then a usage chunk, then [DONE]. Also
answers GET /api/ps like Ollama so the --mem ollama probe can be exercised.
It does no inference: never use its output to judge anything.
"""
from __future__ import annotations

import argparse
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):  # keep test output quiet
        pass

    def do_GET(self):
        if self.path == "/api/ps":
            body = json.dumps({"models": [{"name": "mock", "size": 3_000_000_000}]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_error(404)

    def do_POST(self):
        if not self.path.endswith("/chat/completions"):
            self.send_error(404)
            return
        req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        user = req["messages"][-1]["content"]
        has_image = isinstance(user, list) and any(p.get("type") == "image_url" for p in user)
        text = user if isinstance(user, str) else " ".join(
            p.get("text", "") for p in user if p.get("type") == "text"
        )
        reply = f"MOCK{' (saw image)' if has_image else ''} reply to: {text}".split(" ")

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def send(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")
            self.wfile.flush()

        time.sleep(0.05)  # fake prefill
        for word in reply:
            send({"choices": [{"delta": {"content": word + " "}}]})
            time.sleep(0.01)
        send({"choices": [], "usage": {"completion_tokens": len(reply)}})
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--port", type=int, default=8765)
    args = ap.parse_args()
    print(f"mock server on http://127.0.0.1:{args.port}/v1", flush=True)
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()
