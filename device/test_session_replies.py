"""Synthetic session formats only. Never consult a user's agent directories."""

import json
import os
import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from fastapi.testclient import TestClient

from device import session_replies as reader
from device.api import create_app
from device.config import Settings

try:
    from compression import zstd
except ImportError:
    import zstandard as zstd


def answer(value):
    return dict(
        role="assistant",
        content=[
            dict(type="thinking", thinking="excluded"),
            dict(type="text", text=value),
            dict(type="tool_use", input="excluded"),
        ],
    )


def frame(turn, text, *, end="completed"):
    return [
        {
            "type": "assistant/message",
            "data": dict(turn=turn, step=1, message=answer(text), stream=["excluded"]),
        },
        {"type": "turn/end", "data": dict(turn=turn, reason=dict(kind=end))},
    ]


def lines(rows):
    return b"".join(json.dumps(row).encode() + b"\n" for row in rows)


class ReplyTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.project = self.root / "work"
        self.project.mkdir(mode=0o700)
        self.roots = {
            tool: self.root / tool for tool in ("Codex", "OMP", "Claude Code", "DeepSeek Harness")
        }
        for folder in self.roots.values():
            folder.mkdir(mode=0o700)
        self.enterContext(patch("device.catalog.roots", return_value=self.roots))
        self.settings = Settings(
            directory=self.root / "out", projects={"Example": self.project}, resume=True
        )
        self.app = create_app(self.root, self.settings)
        self.store = self.app.state.store
        self.api = self.enterContext(TestClient(self.app))
        self.phone, self.auth = self.pair(["sessions", "replies"])

    def pair(self, grants):
        code = self.store.invite(self.settings, grants)["code"]
        client = self.store.enroll(code, "test")
        return client["id"], {"authorization": "Bearer " + client["token"]}

    def index(self):
        response = self.api.get("/api/sessions", headers=self.auth)
        self.assertEqual(response.status_code, 200)
        self.assertNotIn("excluded", response.text)
        self.assertNotIn("hello", response.text)
        return {
            row["tool"]: "/api/sessions/" + row["ref"] + "/replies"
            for row in response.json()["sessions"]
        }

    def read(self, url):
        response = self.api.get(url, headers=self.auth)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.headers["cache-control"], "no-store")
        self.assertNotIn("excluded", response.text)
        self.assertNotIn(str(self.project), response.text)
        return response.json()

    def test_project_list_follows_local_grants_without_repairing(self):
        phone, auth = self.pair([])

        def projects():
            return self.api.get("/api/status", headers=auth).json()["projects"]

        self.assertEqual(projects(), [])
        self.assertTrue(self.store.set_grants(phone, ["sessions"]))
        self.assertEqual(projects(), ["Example"])
        self.assertTrue(self.store.set_grants(phone, ["review"]))
        self.assertEqual(projects(), ["Example"])
        self.settings.projects.update({"Docs": self.root / "docs", "Private": self.root / "private"})
        self.settings.web_projects = ["Docs"]
        self.settings.previews = {"Example": "http://127.0.0.1:8111", "Extra": "http://127.0.0.1:8112"}
        self.assertTrue(self.store.set_grants(phone, ["preview"]))
        self.assertEqual(projects(), ["Docs", "Example"])
        self.assertTrue(self.store.set_grants(phone, []))
        self.assertEqual(projects(), [])

    def test_tool_formats_and_status_only_clients(self):
        for origin in ("Codex Desktop", "codex_cli_rs"):
            (self.roots["Codex"] / (origin + ".jsonl")).write_bytes(
                lines(
                    [
                        dict(
                            type="session_meta",
                            payload=dict(
                                id=origin.replace(" ", ""), originator=origin, cwd=str(self.project)
                            ),
                        ),
                        dict(
                            type="response_item",
                            payload=dict(type="message", role="user", content="excluded"),
                        ),
                        dict(
                            type="event_msg",
                            payload=dict(type="task_complete", last_agent_message="hello"),
                        ),
                        dict(type="event_msg", payload=dict(type="agent_message", message="excluded")),
                    ]
                )
            )
        (self.roots["Claude Code"] / "sample.jsonl").write_bytes(
            lines(
                [
                    dict(
                        type="assistant",
                        sessionId="a",
                        cwd=str(self.project),
                        message={**answer("hello"), "stop_reason": "end_turn"},
                    ),
                    dict(
                        type="assistant",
                        sessionId="b",
                        cwd=str(self.project),
                        message={**answer("excluded"), "stop_reason": "end_turn"},
                    ),
                ]
            )
        )
        (self.roots["OMP"] / "sample.jsonl").write_bytes(
            lines(
                [
                    dict(type="session", id="omp", cwd=str(self.project)),
                    dict(type="message", message={**answer("hello"), "stopReason": "stop"}),
                ]
            )
        )
        (self.roots["DeepSeek Harness"] / "session.v4.jsonl.zstd").write_bytes(
            zstd.compress(lines([dict(type="session", id="dsh", cwd=str(self.project))]))
            + zstd.compress(
                lines(frame(1, "hello") + frame(2, "excluded", end="aborted") + frame(3, "excluded")[:1])
            )
        )
        endpoints = self.index()
        self.assertEqual(set(endpoints), set(reader.catalog.TOOLS))
        _, limited = self.pair(["sessions", "resume"])
        for tool, url in endpoints.items():
            with self.subTest(tool=tool):
                self.assertEqual(self.api.get(url, headers=limited).status_code, 403)
                self.assertEqual(self.read(url)["messages"], ["hello"])
        with self.assertRaises(ValueError):
            self.pair(["replies"])
        with self.assertRaises(ValueError):
            self.store.set_grants(self.phone, ["replies"])
        self.assertEqual(
            self.api.get("/api/sessions/unknown/replies", headers=self.auth).status_code, 404
        )

    def test_only_final_assistant_text_blocks(self):
        for tool, kind, stop in (
            ("OMP", "message", {"stopReason": "stop"}),
            ("Claude Code", "assistant", {"stop_reason": "end_turn"}),
        ):
            good = dict(type=kind, message={**answer("hello"), **stop})
            self.assertEqual(reader.visible_text(tool, good), "hello")
            for changed in (
                {"isSidechain": True},
                {"isMeta": True},
                {"type": "user"},
                {"message": answer("excluded")},
                {"message": {**good["message"], "role": "user"}},
                {"message": {**good["message"], "content": "excluded"}},
                {
                    "message": {
                        **good["message"],
                        "content": [dict(type="tool_result", content="excluded")],
                    }
                },
            ):
                self.assertIsNone(reader.visible_text(tool, {**good, **changed}))

    def test_cached_and_fresh_replies_reject_redirected_parent(self):
        folder = self.project / "app"
        folder.mkdir()
        self.settings.projects["Example"] = folder
        rows = [
            dict(type="session", id="example", cwd=str(folder)),
            dict(type="message", message={**answer("before"), "stopReason": "stop"}),
        ]
        (self.roots["OMP"] / "example.jsonl").write_bytes(lines(rows))
        url = self.index()["OMP"]
        self.assertEqual(self.api.get(url, headers=self.auth).status_code, 200)
        self.project.rename(self.root / "previous")
        (self.root / "other/app").mkdir(parents=True)
        if os.name == "nt":
            # A local directory junction needs no Windows symlink privilege.
            subprocess.run(
                ["cmd.exe", "/d", "/c", "mklink", "/J", "work", "other"],
                cwd=self.root,
                check=True,
                capture_output=True,
            )
            self.assertTrue(self.project.is_junction())
        else:
            self.project.symlink_to(self.root / "other", target_is_directory=True)
        self.assertIn(self.api.get(url, headers=self.auth).status_code, (404, 409))
        self.app.state.catalog.scanned = 0
        self.assertEqual(self.index(), {})

    def test_bound_filter_and_identity_swap(self):
        path = self.roots["OMP"] / "a.jsonl"
        header = dict(type="session", id="sample", cwd=str(self.project))

        def message(value):
            return dict(type="message", message={**answer(value), "stopReason": "stop"})

        rows = [header] + [
            message(x)
            for x in [
                "earliest",
                "一",
                "二",
                "三",
                "password=excluded",
                "x" * 3001,
                "<think>excluded</think>",
                "http://excluded.invalid",
                "x\u202eexcluded",
                "口令 excluded",
            ]
        ]
        path.write_bytes(lines(rows) + json.dumps(message("excluded")).encode())
        url = self.index()["OMP"]
        result = self.read(url)
        self.assertEqual(result["messages"], ["三", "二", "一"])
        self.assertTrue(result["hidden"])
        path.write_bytes(lines([{**header, "cwd": str(self.root)}, message("excluded")]))
        self.assertIn(self.api.get(url, headers=self.auth).status_code, (404, 409))
        path.unlink()
        other = self.root / "outside"
        other.write_bytes(lines([header, message("excluded")]))
        os.link(other, path)
        self.assertIn(self.api.get(url, headers=self.auth).status_code, (404, 409))

    def test_sqlite_current_segment_only_and_compressed_row(self):
        base = self.roots["DeepSeek Harness"] / ".segments"
        base.mkdir(mode=0o700)
        db = sqlite3.connect(base / "sessions.sqlite")
        try:
            db.executescript("""
            CREATE TABLE sessions(session_id, cwd, created_at, parent_session, head_segment_id);
            CREATE TABLE events(segment_id, seq, type, time, codec, data);
            """)
            db.execute("INSERT INTO sessions VALUES ('test', ?, 1, NULL, 2)", (str(self.project),))
            for segment, text in ((2, "hello"), (3, "excluded")):
                for i, row in enumerate(frame(1, text)):
                    data = json.dumps(row["data"])
                    db.execute(
                        "INSERT INTO events VALUES(?,?,?,2,?,?)",
                        (
                            segment,
                            i,
                            row["type"],
                            int(i == 0),
                            data if i else zstd.compress(data.encode()),
                        ),
                    )
            db.commit()
        finally:
            db.close()
        self.assertEqual(self.read(self.index()["DeepSeek Harness"])["messages"], ["hello"])

    def test_damaged_or_interrupted_last_event_hides_intermediate_text(self):
        path = self.roots["DeepSeek Harness"] / "session.jsonl"
        head = dict(type="session", id="dsh", cwd=str(self.project))
        earlier, end = frame(1, "excluded")
        last = frame(1, "excluded")[0]
        last["data"]["interrupted"] = True
        for middle in (
            b"broken\n",
            lines([dict(type="assistant/message", data={})]),
            lines([last]),
            lines([frame(1, "x", end="aborted")[1]]),
            lines([frame(1, "x" * (reader.MAX_EVENT + 1))[0]]),
        ):
            path.write_bytes(lines([head, earlier]) + middle + lines([end]))
            self.assertEqual(self.read(self.index()["DeepSeek Harness"])["messages"], [])

    def test_revocation_while_reading_prevents_response(self):
        path = self.roots["OMP"] / "a.jsonl"
        path.write_bytes(lines([dict(type="session", id="sample", cwd=str(self.project))]))
        url = self.index()["OMP"]

        def revoked(*_):
            self.store.set_grants(self.phone, ["sessions"])
            return dict(messages=["excluded"])

        with patch.object(reader, "load_replies", revoked):
            reply = self.api.get(url, headers=self.auth)
        self.assertEqual(reply.status_code, 403)
        self.assertNotIn("excluded", reply.text)
