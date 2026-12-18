#!/usr/bin/env python3
"""Tests for gitlab/mr-comment.sh against a local stub of the GitLab v4 API."""

import json
import os
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

SCRIPT = Path(__file__).resolve().parent.parent / "mr-comment.sh"
NOTES_PREFIX = "/api/v4/projects/123/merge_requests/7/notes"


class StubGitLabServer(HTTPServer):
    def __init__(self):
        self.reset()
        super().__init__(("127.0.0.1", 0), _Handler)

    def reset(self, *, user_id=42, notes=None, fail_user=False):
        self.user_id = user_id
        self.fail_user = fail_user
        self.notes = [dict(n) for n in (notes or [])]
        self.next_id = max((n["id"] for n in self.notes), default=0) + 1
        self.requests = []


class _Handler(BaseHTTPRequestHandler):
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
        return json.loads(self.rfile.read(length).decode("utf-8")) if length else {}

    def _record(self, method, path):
        self.server.requests.append({
            "method": method,
            "path": path,
            "token": self.headers.get("PRIVATE-TOKEN", ""),
        })

    def do_GET(self):
        parsed = urlparse(self.path)
        self._record("GET", parsed.path)

        if parsed.path == "/api/v4/user":
            if self.server.fail_user:
                return self._send(500, {"message": "internal error"})
            return self._send(200, {"id": self.server.user_id})

        if parsed.path == NOTES_PREFIX:
            qs = parse_qs(parsed.query)
            per_page = int(qs.get("per_page", ["20"])[0])
            page = int(qs.get("page", ["1"])[0])
            start = (page - 1) * per_page
            return self._send(200, self.server.notes[start:start + per_page])

        self._send(404, {"message": "not found"})

    def do_POST(self):
        path = urlparse(self.path).path
        data = self._read_json()
        self._record("POST", path)

        if path == NOTES_PREFIX:
            note = {
                "id": self.server.next_id,
                "body": data.get("body", ""),
                "author": {"id": self.server.user_id},
            }
            self.server.next_id += 1
            self.server.notes.insert(0, note)
            return self._send(201, note)

        self._send(404, {"message": "not found"})

    def do_PUT(self):
        path = urlparse(self.path).path
        data = self._read_json()
        self._record("PUT", path)

        if path.startswith(NOTES_PREFIX + "/"):
            note_id = int(path.rsplit("/", 1)[1])
            for note in self.server.notes:
                if note["id"] == note_id:
                    note["body"] = data.get("body", "")
                    return self._send(200, note)

        self._send(404, {"message": "not found"})


class TestMrComment(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = StubGitLabServer()
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.api_url = f"http://127.0.0.1:{cls.server.server_address[1]}/api/v4"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def setUp(self):
        self.server.reset()
        self.tmpdir = tempfile.TemporaryDirectory()
        self.summary = Path(self.tmpdir.name) / "summary.md"
        self.summary.write_text("## Validation\n\n:white_check_mark: All checks passed.")

    def tearDown(self):
        self.tmpdir.cleanup()

    def run_script(self, *args, **env_overrides):
        env = {
            **os.environ,
            "CI_API_V4_URL": self.api_url,
            "CI_PROJECT_ID": "123",
            "CI_MERGE_REQUEST_IID": "7",
            "GITLAB_MR_COMMENT_TOKEN": "test-token",
            **env_overrides,
        }
        return subprocess.run(
            ["bash", str(SCRIPT), *args],
            env=env,
            capture_output=True,
            text=True,
        )

    def test_skips_without_token_or_mr_or_summary(self):
        for label, args, overrides in [
            ("no token", (str(self.summary), "hdr"), {"GITLAB_MR_COMMENT_TOKEN": ""}),
            ("no MR IID", (str(self.summary), "hdr"), {"CI_MERGE_REQUEST_IID": ""}),
            ("empty summary", (str(Path(self.tmpdir.name) / "empty.md"), "hdr"), {}),
        ]:
            with self.subTest(label):
                self.server.reset()
                res = self.run_script(*args, **overrides)
                self.assertEqual(res.returncode, 0)
                self.assertEqual(self.server.requests, [])

    def test_rejects_invalid_inputs_before_api_call(self):
        for label, args in [
            ("header with colon", (str(self.summary), "bad:header")),
            ("revision closing HTML comment", (str(self.summary), "ok-header", "abc --> <script>")),
        ]:
            with self.subTest(label):
                self.server.reset()
                res = self.run_script(*args)
                self.assertNotEqual(res.returncode, 0)
                self.assertEqual(self.server.requests, [])

    def test_create_and_edit_sticky_comment(self):
        res = self.run_script(str(self.summary), "submission-validation")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.server.requests[-1]["method"], "POST")
        self.assertEqual(self.server.requests[-1]["token"], "test-token")
        self.assertEqual(len(self.server.notes), 1)
        self.assertEqual(
            self.server.notes[0]["body"],
            "<!-- hubverse-comment:submission-validation -->\n"
            "## Validation\n\n:white_check_mark: All checks passed.",
        )

        self.summary.write_text("## Validation\n\n:x: Failed.")
        res = self.run_script(str(self.summary), "submission-validation")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.server.requests[-1]["method"], "PUT")
        self.assertEqual(self.server.requests[-1]["path"], f"{NOTES_PREFIX}/1")
        self.assertEqual(len(self.server.notes), 1)
        self.assertEqual(
            self.server.notes[0]["body"],
            "<!-- hubverse-comment:submission-validation -->\n"
            "## Validation\n\n:x: Failed.",
        )

    def test_revision_edits_same_and_posts_new(self):
        self.summary.write_text("Result A.")
        self.run_script(str(self.summary), "submission-validation", "rev-a")
        self.summary.write_text("Result A updated.")
        res = self.run_script(str(self.summary), "submission-validation", "rev-a")

        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.server.requests[-1]["method"], "PUT")
        self.assertEqual(len(self.server.notes), 1)
        self.assertEqual(
            self.server.notes[0]["body"],
            "<!-- hubverse-comment:submission-validation:rev-a -->\n"
            "Result A updated.\n\n---\n<sub>Results for revision `rev-a`</sub>",
        )

        sha = "0123456789abcdef0123456789abcdef01234567"
        self.summary.write_text("Result B.")
        res = self.run_script(str(self.summary), "submission-validation", sha)

        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.server.requests[-1]["method"], "POST")
        self.assertEqual(len(self.server.notes), 2)
        self.assertEqual(
            self.server.notes[0]["body"],
            f"<!-- hubverse-comment:submission-validation:{sha} -->\n"
            "Result B.\n\n---\n<sub>Results for commit `0123456`</sub>",
        )

    def test_ignores_marker_authored_by_other_user(self):
        self.server.reset(
            user_id=42,
            notes=[{
                "id": 9,
                "body": "<!-- hubverse-comment:submission-validation -->\nspoofed",
                "author": {"id": 99},
            }],
        )
        res = self.run_script(str(self.summary), "submission-validation")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.server.requests[-1]["method"], "POST")
        self.assertEqual(len(self.server.notes), 2)

    def test_paginates_to_find_existing_note(self):
        other_notes = [{"id": i, "body": "other", "author": {"id": 99}} for i in range(1, 101)]
        target = {
            "id": 500,
            "body": "<!-- hubverse-comment:submission-validation -->\nold",
            "author": {"id": 42},
        }
        self.server.reset(user_id=42, notes=[*other_notes, target])

        res = self.run_script(str(self.summary), "submission-validation")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.server.requests[-1]["method"], "PUT")
        self.assertEqual(self.server.requests[-1]["path"], f"{NOTES_PREFIX}/500")

    def test_user_lookup_failure_falls_back_to_post(self):
        self.server.reset(
            user_id=42,
            fail_user=True,
            notes=[{
                "id": 1,
                "body": "<!-- hubverse-comment:submission-validation -->\nold",
                "author": {"id": 42},
            }],
        )
        res = self.run_script(str(self.summary), "submission-validation")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.server.requests[-1]["method"], "POST")


if __name__ == "__main__":
    unittest.main()
