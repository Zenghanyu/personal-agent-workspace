import asyncio
import json
import os
import sqlite3
import sys
import time
import unittest
import uuid
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import AsyncMock, patch

from fastapi.testclient import TestClient

from device import interactive
from device.api import create_app
from device.config import Settings
from device.sessions import COMMANDS, agent_command, agent_path, latest_state, recent_activity, scan
from device.test_task_files import SCRIPT


class SessionTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.project = self.root / "allowed"
        self.project.mkdir()
        self.settings = Settings(
            directory=self.root / "files", projects={"mobile": self.project}, resume=True
        )
        self.roots = {
            name: self.root / name for name in ("Codex", "Claude Code", "OMP", "DeepSeek Harness")
        }
        for root in self.roots.values():
            root.mkdir()

    def write(self, agent, name, *rows):
        path = self.roots[agent] / (name + ".jsonl")
        path.write_text("\n".join(json.dumps(r) for r in rows) + "\n")
        os.utime(path, (time.time() - 15,) * 2)
        return path

    def create_sessions(self):
        for origin in ("codex_cli_rs", "Codex Desktop"):
            self.write(
                "Codex",
                origin,
                dict(
                    type="session_meta",
                    payload=dict(id=str(uuid.uuid4()), originator=origin, cwd=str(self.project)),
                ),
                dict(
                    type="event_msg", payload=dict(type="task_complete", last_agent_message="classified")
                ),
            )
        self.write(
            "Claude Code",
            "c",
            dict(
                type="assistant",
                cwd=str(self.project),
                sessionId=str(uuid.uuid4()),
                message=dict(stop_reason="end_turn", content="classified"),
            ),
        )
        self.write(
            "OMP",
            "o",
            dict(type="session", id="omp-session", cwd=str(self.project)),
            dict(type="message", message=dict(role="assistant", stopReason="stop", text="classified")),
        )
        self.write(
            "DeepSeek Harness",
            "session.v3",
            dict(type="session", id="dsh-a", cwd=str(self.project)),
            dict(type="turn/end"),
        )

    @unittest.skipUnless(sys.platform == "darwin", "Finder launch environment")
    def test_finder_discovers_omp_and_supplies_bun_only_to_its_child(self):
        folder = self.root / ".bun/bin"
        folder.mkdir(parents=True)
        omp = folder / "omp"
        omp.write_text("#!/usr/bin/env bun\n" + SCRIPT)
        omp.chmod(0o700)
        self.write(
            "OMP",
            "o",
            dict(type="session", id="omp-session", cwd=str(self.project)),
            dict(type="message", message=dict(role="assistant", stopReason="stop")),
        )
        with patch.dict(os.environ, {"HOME": str(self.root), "PATH": "/usr/bin:/bin"}):
            self.assertIn(str(folder), agent_path().split(os.pathsep))
            with patch("device.sessions.agent_path", return_value=str(folder)):
                self.assertIsNone(agent_command("OMP"))
            bun = folder / "bun"
            bun.write_text(f'#!/bin/sh\nexec "{sys.executable}" -u "$@"\n')
            bun.chmod(0o700)
            (session,) = scan(self.settings, self.roots).values()
            self.assertEqual(session.executable, str(omp))
            self.assertEqual(
                asyncio.run(interactive.resume(session, "fixture", AsyncMock())), ("plain", None)
            )
            self.assertEqual(os.environ["PATH"], "/usr/bin:/bin")

    def test_grants_and_discovery(self):
        self.create_sessions()
        api = create_app(self.root, self.settings)
        with (
            patch("device.catalog.roots", return_value=self.roots),
            patch("shutil.which", return_value="agent"),
            TestClient(api) as client,
        ):
            for grants in (["files"], ["sessions"], ["sessions", "resume"]):
                invite = api.state.store.invite(self.settings, grants)
                token = api.state.store.enroll(invite["code"], "phone")["token"]
                r = client.get("/api/sessions", headers={"Authorization": f"Bearer {token}"})
                if "sessions" not in grants:
                    self.assertEqual(r.status_code, 403)
                    continue
                self.assertEqual(r.status_code, 200)
                self.assertNotIn(str(self.project), r.text)
                self.assertNotIn("classified", r.text)
                self.assertNotIn("omp-session", r.text)
                sessions = r.json()["sessions"]
                self.assertCountEqual([s["tool"] for s in sessions], COMMANDS)
                self.assertTrue(all(s["resumable"] == ("resume" in grants) for s in sessions))
                self.assertTrue(all(s["project"] == "mobile" for s in sessions))
            self.settings.resume = False
            self.assertNotIn(
                "resume",
                client.get("/api/status", headers={"Authorization": f"Bearer {token}"}).json()["grants"],
            )

    def test_recent_events_are_bounded_and_never_include_session_content(self):
        self.create_sessions()
        found = list(scan(self.settings, self.roots).values())
        for entry in found:
            events = {
                "Codex App": [
                    dict(type="event_msg", payload=dict(type="task_started")),
                    dict(
                        type="response_item", payload=dict(type="function_call", name="classified")
                    ),
                    dict(
                        type="response_item",
                        payload=dict(type="function_call_output", output="classified"),
                    ),
                ],
                "Codex CLI": [
                    dict(type="event_msg", payload=dict(type="user_message", message="classified")),
                    dict(
                        type="response_item",
                        payload=dict(type="custom_tool_call", input="classified"),
                    ),
                ],
                "OMP": [
                    dict(type="message", message=dict(role="user", content="classified")),
                    dict(type="message", message=dict(role="assistant", stopReason="toolUse")),
                    dict(type="message", message=dict(role="toolResult", content="classified")),
                ],
                "Claude Code": [
                    dict(type="user", message=dict(content="classified")),
                    dict(type="assistant", message=dict(stop_reason="tool_use")),
                    dict(
                        type="user",
                        message=dict(content=[dict(type="tool_result", content="classified")]),
                    ),
                ],
                "DeepSeek Harness": [
                    dict(type="turn/start"),
                    dict(type="step/start"),
                    dict(type="assistant/message", data=dict(content="classified")),
                ],
            }[entry.tool]
            with entry.path.open("a") as target:
                for event in events:
                    if entry.tool == "Claude Code":
                        event.update(sessionId=entry.identifier, cwd=str(self.project))
                    target.write(json.dumps(event) + "\n")
            os.utime(entry.path, (time.time() - 35,) * 2)
        api = create_app(self.root, self.settings)
        with patch("device.catalog.roots", return_value=self.roots), TestClient(api) as client:
            code = api.state.store.invite(self.settings, ["sessions"])["code"]
            token = api.state.store.enroll(code, "phone")["token"]
            headers = {"Authorization": f"Bearer {token}"}
            reply = client.get("/api/sessions", headers=headers)
            self.assertEqual(reply.status_code, 200)
            self.assertNotIn("classified", reply.text)
            self.assertNotIn(str(self.project), reply.text)
            self.assertNotIn("omp-session", reply.text)
            body = reply.json()
            self.assertEqual(len(body["sessions"]), 5)
            for item in body["sessions"]:
                self.assertEqual(item["state"], "busy")
                self.assertFalse(item["resumable"])
                self.assertNotIn("activity", item)
                expected = {
                    "Codex CLI": ["request", "tool"],
                    "Codex App": ["start", "tool", "result"],
                    "DeepSeek Harness": ["start", "step", "reply"],
                }.get(item["tool"], ["request", "tool", "result"])
                self.assertEqual(body["activity"][item["ref"]], expected)

            path = self.roots["OMP"] / "o.jsonl"
            with path.open("a") as stream:
                for _ in range(5):
                    for message in [
                        dict(role="assistant", stopReason="toolUse"),
                        dict(role="toolResult"),
                    ]:
                        stream.write(json.dumps(dict(type="message", message=message)) + "\n")
            fresh = client.get("/api/sessions?fresh=true", headers=headers).json()
            omp = next(s for s in body["sessions"] if s["tool"] == "OMP")
            self.assertEqual(
                fresh["activity"][omp["ref"]], ["result", "tool", "result", "tool", "result"]
            )
            with path.open("a") as stream:
                stream.write('{"type":')
            os.utime(path, (time.time() - 35,) * 2)
            fresh = client.get("/api/sessions?fresh=true", headers=headers).json()
            self.assertNotIn(omp["ref"], fresh["activity"])
            self.assertEqual(
                next(s for s in fresh["sessions"] if s["tool"] == "OMP")["state"], "unknown"
            )

    def test_only_the_current_turn_and_original_project_supply_progress(self):
        start = dict(type="message", message=dict(role="user"))
        tool = dict(type="message", message=dict(role="assistant", stopReason="toolUse"))
        for reason, final in [("error", "failed"), ("aborted", "stopped"), ("stop", "end")]:
            stop = dict(type="message", message=dict(role="assistant", stopReason=reason))
            rows = [stop, tool, tool, start, stop, tool]
            self.assertEqual(recent_activity("OMP", rows), ("idle", ("request", "tool", final)))
            self.assertEqual(recent_activity("OMP", [tool, stop, start]), ("busy", ("tool",)))
        old = dict(
            type="assistant", message=dict(stop_reason="end_turn"), sessionId="one", cwd="/a"
        )
        for mismatch in (dict(isSidechain=True), dict(cwd="/b"), dict(sessionId="two")):
            self.assertEqual(
                recent_activity("Claude Code", [{**old, **mismatch}, old], "one", "/a"),
                ("unknown", ()),
            )
        self.create_sessions()
        api = create_app(self.root, self.settings)
        with patch("device.catalog.roots", return_value=self.roots), TestClient(api) as client:
            code = api.state.store.invite(self.settings, ["sessions"])["code"]
            token = api.state.store.enroll(code, "phone")["token"]
            headers = {"Authorization": f"Bearer {token}"}
            first = client.get("/api/sessions", headers=headers).json()
            self.assertEqual(len(first["activity"]), 5)
            ref = first["sessions"][0]["ref"]
            api.state.catalog.active.add(ref)
            held = client.get("/api/sessions", headers=headers).json()
            self.assertNotIn(ref, held["activity"])
            self.assertEqual(held["sessions"][0]["state"], "busy")
            self.project.rename(self.root / "moved")
            final = client.get("/api/sessions", headers=headers).json()
            self.assertEqual(final["sessions"], [])
            self.assertEqual(final["activity"], {})

    def test_authority_is_rechecked_when_a_session_scan_finishes(self):
        self.create_sessions()
        api = create_app(self.root, self.settings)
        store = api.state.store
        code = store.invite(self.settings, ["sessions", "resume"])["code"]
        bearer = "Bearer " + store.enroll(code, "phone")["token"]
        owner = store.authenticate(bearer)["id"]

        def revoke(settings):
            items = scan(settings, self.roots)
            self.assertTrue(store.set_grants(owner, []))
            return items

        with patch("device.sessions.scan", side_effect=revoke), TestClient(api) as client:
            reply = client.get("/api/sessions?fresh=true", headers={"Authorization": bearer})
            self.assertEqual(reply.status_code, 403)
            self.assertNotIn("mobile", reply.text)

    def test_busy_and_unknown(self):
        self.assertEqual(latest_state("OMP", [dict(type="message", message=dict(role="user"))]), "busy")
        self.assertEqual(
            latest_state("Codex App", [dict(type="event_msg", payload=dict(type="task_started"))]),
            "busy",
        )
        self.assertEqual(latest_state("DeepSeek Harness", [dict(type="turn/start")]), "busy")
        self.assertEqual(
            latest_state("Claude Code", [dict(type="assistant", message=dict(stop_reason="tool_use"))]),
            "busy",
        )
        self.assertEqual(latest_state("Claude Code", []), "unknown")
        for event in ("function_call_output", "custom_tool_call_output"):
            self.assertEqual(
                latest_state(
                    "Codex CLI",
                    [
                        dict(type="response_item", payload=dict(type=event)),
                        dict(type="event_msg", payload=dict(type="task_complete")),
                    ],
                ),
                "busy",
            )
        self.create_sessions()
        os.utime(self.roots["OMP"] / "o.jsonl", None)
        record = next(s for s in scan(self.settings, self.roots).values() if s.tool == "OMP")
        self.assertFalse(record.public(True)["resumable"])

    def test_current_exec_and_multiframe_harness_formats(self):
        try:
            from compression import zstd
        except ImportError:
            import zstandard as zstd

        self.write(
            "Codex",
            "exec",
            dict(
                type="session_meta",
                payload=dict(
                    id=str(uuid.uuid4()), source="exec", originator="codex_exec", cwd=str(self.project)
                ),
            ),
            dict(type="event_msg", payload=dict(type="task_complete")),
        )

        def frame(*rows):
            return zstd.compress("".join(json.dumps(row) + "\n" for row in rows).encode())

        root = self.roots["DeepSeek Harness"]
        path = root / "session.v4.jsonl.zstd"
        meta = dict(
            type="session", id="session-123", cwd=str(self.project), version=4, delegationDepth=0
        )
        path.write_bytes(
            frame(meta)
            + frame(dict(type="user/message"))
            + frame(dict(type="turn/end"))
            + frame(dict(type="session/title"))
        )
        os.utime(path, (time.time() - 12,) * 2)
        (root / "session.v5.jsonl.zstd").write_bytes(
            frame({**meta, "delegationDepth": 1, "id": "child"})
        )
        (root / "session.v6.jsonl.zstd").write_bytes(b"not a session")
        self.assertCountEqual(
            [(s.tool, s.state) for s in scan(self.settings, self.roots).values()],
            [("Codex CLI", "idle"), ("DeepSeek Harness", "idle")],
        )
        with path.open("ab") as f:
            f.write(frame(dict(type="turn/start")))
        os.utime(path, (time.time() - 12,) * 2)
        current = next(
            s for s in scan(self.settings, self.roots).values() if s.tool == "DeepSeek Harness"
        )
        self.assertEqual(current.state, "busy")

    def test_torn_newest_event_never_exposes_a_previous_idle_turn(self):
        self.create_sessions()
        entries = list(scan(self.settings, self.roots).values())
        self.assertCountEqual([s.tool for s in entries], COMMANDS)
        originals = {s.path: s.path.read_bytes() for s in entries}
        for data in (b'{"type":', b'{"type":"turn/end"}', b'not-json\n', b'[]\n'):
            for path, original in originals.items():
                path.write_bytes(original + data)
                os.utime(path, (time.time() - 60,) * 2)
            with patch("device.sessions.agent_command", return_value="fixture"):
                sessions = list(scan(self.settings, self.roots).values())
            self.assertCountEqual([s.tool for s in sessions], COMMANDS)
            for session in sessions:
                with self.subTest(tool=session.tool, data=data):
                    self.assertEqual(session.state, "unknown")
                    self.assertFalse(session.public(True)["resumable"])
                    self.assertFalse(session.public(True)["canWaitForIdle"])
        for path, original in originals.items():
            path.write_bytes(original)
            os.utime(path, (time.time() - 60,) * 2)
        self.assertEqual({s.state for s in scan(self.settings, self.roots).values()}, {"idle"})

    def test_torn_harness_frame_does_not_uncover_an_old_end_event(self):
        try:
            from compression import zstd
        except ImportError:
            import zstandard as zstd

        path = self.roots["DeepSeek Harness"] / "session.v5.jsonl.zstd"
        head = dict(type="session", id="session-1", cwd=str(self.project))
        idle = zstd.compress((json.dumps(head) + '\n{"type":"turn/end"}\n').encode())
        new = zstd.compress(b'{"type":"turn/start"}\n')
        for suffix in [new[:2], new[:8], new[:-1], new]:
            path.write_bytes(idle + suffix)
            os.utime(path, (time.time() - 60,) * 2)
            with self.subTest(length=len(suffix)):
                (entry,) = scan(self.settings, self.roots).values()
                self.assertEqual(entry.state, "busy" if suffix == new else "unknown")

    def test_harness_active_segment_beats_stale_json_copy_even_if_never_reopened(self):
        root = self.roots["DeepSeek Harness"] / ".segments"
        root.mkdir()
        path = root / "sessions.sqlite"
        db = sqlite3.connect(path)
        try:
            db.executescript("""
                CREATE TABLE sessions(session_id, cwd, created_at, parent_session, last_opened_at, head_segment_id);
                CREATE TABLE events(segment_id, seq, type, time);
                INSERT INTO events VALUES (2,1,'turn/end',2000),(2,2,'turn/start',4000),(3,1,'turn/end',6000);
            """)
            db.execute("INSERT INTO sessions VALUES ('dsh-id',?,1000,NULL,NULL,2)", (str(self.project),))
            db.commit()
            old = self.write(
                "DeepSeek Harness", "session",
                dict(type="session", id="dsh-id", cwd=str(self.project)), dict(type="turn/end")
            )
            os.utime(old, (3, 3))
            for opened in (None, 1200):
                db.execute("UPDATE sessions SET last_opened_at=?", (opened,))
                db.commit()
                with self.subTest(opened=opened):
                    (entry,) = scan(self.settings, self.roots).values()
                    self.assertEqual((entry.path, entry.state, entry.updated), (path, "busy", 4))
            db.execute("INSERT INTO events VALUES (2,3,'turn/end',5000)")
            db.commit()
            (entry,) = scan(self.settings, self.roots).values()
            self.assertEqual((entry.path, entry.state, entry.updated), (path, "idle", 5))
        finally:
            db.close()

    def test_replacing_a_parent_with_a_symlink_does_not_retarget_discovery(self):
        parent = self.root / "workspace"
        (parent / "app").mkdir(parents=True)
        self.settings.projects["mobile"] = parent / "app"
        self.write("OMP", "o", dict(type="session", id="qa", cwd=str(parent / "app")))
        self.assertEqual(len(scan(self.settings, self.roots)), 1)
        parent.rename(self.root / "saved")
        other = self.root / "different"
        (other / "app").mkdir(parents=True)
        parent.symlink_to(other, target_is_directory=True)
        self.assertFalse((parent / "app").is_symlink())
        self.assertEqual(scan(self.settings, self.roots), {})

    def test_outside_project_and_option_injection(self):
        other = self.root / "other"
        other.mkdir()
        link = self.project / "escape"
        link.symlink_to(other, target_is_directory=True)
        for index, (identifier, cwd) in enumerate(
            [("id1", other), ("id2", link), ("--help", self.project)]
        ):
            self.write("OMP", f"o{index}", dict(type="session", id=identifier, cwd=str(cwd)))
        self.assertEqual(scan(self.settings, self.roots), {})

    def test_sqlite_segments(self):
        root = self.roots["DeepSeek Harness"] / ".segments"
        root.mkdir()
        db = sqlite3.connect(root / "sessions.sqlite")
        db.executescript("""
            CREATE TABLE sessions(session_id, cwd, created_at, parent_session, last_opened_at, head_segment_id);
            CREATE TABLE events(segment_id, seq, type, time);
            INSERT INTO events VALUES (2,1,'turn/start',2000),(2,2,'turn/end',3000),(3,3,'turn/start',5000);
        """)
        db.execute("INSERT INTO sessions VALUES ('dsh-id',?,1000,NULL,0,2)", (str(self.project),))
        db.commit()
        db.close()
        (session,) = scan(self.settings, self.roots).values()
        self.assertEqual(session.state, "idle")
        self.assertEqual(session.updated, 3)
        self.assertEqual(session.activity, ("start", "end"))
