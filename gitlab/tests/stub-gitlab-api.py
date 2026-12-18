#!/usr/bin/env python3
"""Minimal local stub of the GitLab v4 MR notes API for testing mr-comment.sh.

Usage: stub-gitlab-api.py <port-file>

Serves /api/v4/user and /api/v4/projects/<id>/merge_requests/<iid>/notes[/:id],
plus test control endpoints:
  POST /__reset     JSON body: {"user_id": 42, "notes": [...], "fail_user": false}
  GET  /__state     Returns {"notes": [...], "requests": [...]}
"""

import json
import re
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

NOTES_RE = re.compile(r"^/api/v4/projects/[^/]+/merge_requests/[^/]+/notes(?:/(\d+))?$")


class State:
    def __init__(self):
        self.reset({})

    def reset(self, cfg):
        self.user_id = cfg.get("user_id", 42)
        self.fail_user = bool(cfg.get("fail_user", False))
        self.notes = list(cfg.get("notes", []))
        self.next_id = max((n["id"] for n in self.notes), default=0) + 1
        self.requests = []


state = State()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def _send(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b"{}"
        return json.loads(raw.decode("utf-8"))

    def _record(self, method, parsed, body=None):
        state.requests.append({
            "method": method,
            "path": parsed.path,
            "query": parsed.query,
            "token": self.headers.get("PRIVATE-TOKEN", ""),
            "body": body,
        })

    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path == "/__state":
            return self._send(200, {"notes": state.notes, "requests": state.requests})

        self._record("GET", parsed)

        if parsed.path == "/api/v4/user":
            if state.fail_user:
                return self._send(500, {"message": "internal error"})
            return self._send(200, {"id": state.user_id})

        m = NOTES_RE.match(parsed.path)
        if m and m.group(1) is None:
            qs = parse_qs(parsed.query)
            per_page = int(qs.get("per_page", ["20"])[0])
            page = int(qs.get("page", ["1"])[0])
            start = (page - 1) * per_page
            return self._send(200, state.notes[start:start + per_page])

        self._send(404, {"message": "not found"})

    def do_POST(self):
        parsed = urlparse(self.path)
        data = self._read_json()

        if parsed.path == "/__reset":
            state.reset(data)
            return self._send(200, {"ok": True})

        self._record("POST", parsed, data)

        m = NOTES_RE.match(parsed.path)
        if m and m.group(1) is None:
            note = {
                "id": state.next_id,
                "body": data.get("body", ""),
                "author": {"id": state.user_id},
            }
            state.next_id += 1
            state.notes.insert(0, note)
            return self._send(201, note)

        self._send(404, {"message": "not found"})

    def do_PUT(self):
        parsed = urlparse(self.path)
        data = self._read_json()
        self._record("PUT", parsed, data)

        m = NOTES_RE.match(parsed.path)
        if m and m.group(1) is not None:
            note_id = int(m.group(1))
            for note in state.notes:
                if note["id"] == note_id:
                    note["body"] = data.get("body", "")
                    return self._send(200, note)

        self._send(404, {"message": "not found"})


def main():
    port_file = sys.argv[1]
    server = HTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    with open(port_file, "w", encoding="utf-8") as f:
        f.write(str(port))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
