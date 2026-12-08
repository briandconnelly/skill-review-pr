"""Scripted OpenAI-compatible chat-completions stub for the pi runner-backed fixtures.

Usage: python3 -I pi-stub-provider.py PORT_FILE LOG SCRIPT

Binds 127.0.0.1 on a free port and writes the port to PORT_FILE.
Every request body is appended to LOG as one JSON line.
SCRIPT is a JSON array of turns, consumed one per request:
{"tool": NAME, "args": {...}} streams one tool call, and {"text": TEXT} streams a final answer.
Once the script is exhausted, every further request gets {"text": "STUB-DONE"}.
"""

import http.server
import json
import sys
import threading
import time
from pathlib import Path

PORT_FILE, LOG, SCRIPT = (Path(a) for a in sys.argv[1:4])
TURNS = json.loads(SCRIPT.read_text())
LOCK = threading.Lock()


def chunk(model, choice):
    return {
        "id": "stub",
        "object": "chat.completion.chunk",
        "created": int(time.time()),
        "model": model,
        "choices": [choice],
    }


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("content-length", 0))
        body = json.loads(self.rfile.read(length) or b"{}")
        with LOCK:
            with LOG.open("a") as f:
                f.write(json.dumps(body) + "\n")
            turn = TURNS.pop(0) if TURNS else {"text": "STUB-DONE"}
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()

        def event(delta, finish):
            choice = {"index": 0, "delta": delta, "finish_reason": finish}
            data = json.dumps(chunk(body.get("model"), choice))
            self.wfile.write(f"data: {data}\n\n".encode())

        if "tool" in turn:
            arguments = json.dumps(turn.get("args", {}))
            call = {
                "index": 0,
                "id": f"call-{len(TURNS)}",
                "type": "function",
                "function": {"name": turn["tool"], "arguments": arguments},
            }
            event({"role": "assistant", "tool_calls": [call]}, None)
            event({}, "tool_calls")
        else:
            event({"role": "assistant", "content": turn["text"]}, None)
            event({}, "stop")
        self.wfile.write(b"data: [DONE]\n\n")

    def log_message(self, format, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
tmp = PORT_FILE.with_name(PORT_FILE.name + ".tmp")
tmp.write_text(str(server.server_address[1]))
tmp.replace(PORT_FILE)
server.serve_forever()
