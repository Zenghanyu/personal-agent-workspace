"""Agent-protocol fixtures run locally without credentials, a model or a live project."""

import json
import os
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from fastapi.testclient import TestClient

from device import interactive
from device.agent_questions import (
    acp_request,
    claude_request,
    codex_request,
    omp_request,
)
from device.api import create_app
from device.config import Settings
from device.reviews import Reply

ALLOW = Reply(action="allow")
DENY = Reply(action="deny")


class ProtocolTests(unittest.IsolatedAsyncioTestCase):
    async def test_codex(self):
        ask = AsyncMock(return_value=ALLOW)
        method = "item/commandExecution/requestApproval"
        result = await codex_request(ask, method, {"command": "git status", "cwd": "/demo"}, {})
        self.assertEqual(result, {"decision": "accept"})
        self.assertIn("git status", ask.await_args.args[0].detail)
        self.assertEqual(
            (await codex_request(ask, method, {"command": "--token private"}, {}))["decision"], "decline"
        )
        self.assertEqual(
            (await codex_request(ask, method, dict(availableDecisions=["cancel"]), {}))["decision"],
            "cancel",
        )
        self.assertIsNone(await codex_request(ask, "unknown", {}, {}))
        root = await codex_request(ask, "item/permissions/requestApproval", {}, {})
        self.assertEqual(root["permissions"], {})
        ask.assert_awaited_once()
        ask = AsyncMock(return_value=Reply(action="answer", answers={"target": ["iOS"]}))
        data = {
            "questions": [
                dict(id="target", header="Build", question="Target?", options=[dict(label="iOS")])
            ]
        }
        self.assertEqual(
            (await codex_request(ask, "item/tool/requestUserInput", data, {}))["answers"]["target"][
                "answers"
            ],
            ["iOS"],
        )
        data["questions"][0]["isSecret"] = True
        self.assertEqual(
            (await codex_request(ask, "item/tool/requestUserInput", data, {}))["answers"], {}
        )
        ask.assert_awaited_once()

    async def test_claude_code(self):
        ask = AsyncMock(return_value=ALLOW)
        request = dict(subtype="can_use_tool", tool_name="Bash", input=dict(command="git status"))
        result = await claude_request(ask, request)
        self.assertEqual(result, dict(behavior="allow", updatedInput=request["input"]))
        self.assertEqual(
            (await claude_request(ask, {**request, "tool_name": "ExitPlanMode"}))["behavior"], "deny"
        )
        ask = AsyncMock(return_value=Reply(action="answer", answers={"0": ["iOS"]}))
        params = dict(questions=[dict(header="Build", question="Target?", options=[dict(label="iOS")])])
        answered = await claude_request(
            ask, {**request, "tool_name": "AskUserQuestion", "input": params}
        )
        self.assertEqual(answered["updatedInput"]["answers"], {"Target?": "iOS"})

    async def test_omp_never_authorizes_future_runs(self):
        ask = AsyncMock(return_value=ALLOW)
        event = dict(
            method="select",
            title="Allow tool: bash\nCommand: git status",
            options=["Approve", "Approve bash for this session", "Deny"],
        )
        self.assertEqual(await omp_request(ask, event), {"value": "Approve"})
        self.assertEqual(ask.await_args.args[0].kind, "permission")
        ask.return_value = DENY
        self.assertEqual(await omp_request(ask, event), {"value": "Deny"})
        self.assertTrue((await omp_request(ask, dict(method="input", secret=True)))["cancelled"])
        self.assertTrue((await omp_request(ask, dict(method="form", html="untrusted")))["cancelled"])
        ask.return_value = Reply(action="answer", answers={"os": ["Mac", "iOS"]})
        event = dict(
            method="ask", questions=[dict(id="os", multi=True, question="OS?", options=["iOS", "Mac"])]
        )
        self.assertEqual(
            (await omp_request(ask, event))["answers"], [dict(id="os", selectedOptions=["Mac", "iOS"])]
        )

    async def test_deepseek_must_have_the_matching_operation(self):
        ask = AsyncMock(return_value=ALLOW)
        params = dict(
            options=[dict(kind=k, optionId=k) for k in ("allow_always", "allow_once", "reject_once")]
        )
        self.assertEqual((await acp_request(ask, params, {}))["outcome"]["optionId"], "reject_once")
        ask.assert_not_awaited()
        tool = dict(title="bash", rawInput={"command": "git status"})
        self.assertEqual((await acp_request(ask, params, tool))["outcome"]["optionId"], "allow_once")
        self.assertEqual((await acp_request(ask, {}, tool))["outcome"]["outcome"], "cancelled")


class PreviewTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.session = SimpleNamespace(identifier="qa", cwd=Path.cwd(), tool="Claude Code")
        self.shown = []
        self.peer = SimpleNamespace(send=AsyncMock())

    async def test_codex_preview_is_bound_to_current_thread_turn_and_message(self):
        self.peer.call = AsyncMock(
            side_effect=[
                {},
                {"thread": {"id": "qa", "cwd": str(self.session.cwd)}},
                {"turn": {"id": "t"}},
            ]
        )

        def delta(value="private", **changes):
            params = dict(threadId="qa", turnId="t", itemId="answer", delta=value)
            return dict(method="item/agentMessage/delta", params=params | changes)

        self.peer.read = AsyncMock(
            side_effect=[
                delta(),
                dict(method="item/started", params=dict(item=dict(id="answer", type="agentMessage"))),
                delta(threadId="other"),
                delta(turnId="other"),
                delta(itemId="different"),
                delta(threadId=None),
                {**delta(), "method": "item/reasoning/textDelta"},
                {**delta(), "method": "item/commandExecution/outputDelta"},
                delta("hello"),
                delta(" world"),
                dict(
                    method="item/completed",
                    params=dict(item=dict(id="answer", type="agentMessage", text="final")),
                ),
                delta(),
                dict(method="turn/completed", params=dict(turn=dict(id="t", status="completed"))),
            ]
        )
        result = await interactive.codex(self.peer, self.session, "fixture", None, self.shown.append)
        self.assertEqual(self.shown, ["hello", "hello world", "final"])
        self.assertEqual(result, ("final", None))

    async def test_claude_text_delta_needs_an_assistant_text_block_and_no_parent_tool(self):
        _, args = interactive.adapter(self.session)
        self.assertIn("--include-partial-messages", args)

        def stream(kind, **fields):
            return dict(
                type="stream_event",
                session_id="qa",
                parent_tool_use_id=None,
                event=dict(type=kind, **fields),
            )

        def block(kind):
            return stream("content_block_start", index=1, content_block=dict(type=kind))

        def delta(text="private", kind="text_delta", index=1):
            return stream("content_block_delta", index=index, delta=dict(type=kind, text=text))

        self.peer.read = AsyncMock(
            side_effect=[
                stream("message_start", message=dict(role="user")),
                block("text"),
                delta(),
                stream("message_start", message=dict(role="assistant")),
                block("thinking"),
                delta(),
                block("tool_use"),
                delta(),
                block("text"),
                delta(kind="thinking_delta"),
                delta(kind="input_json_delta"),
                delta(index=0),
                delta(index=True),
                {**delta(), "parent_tool_use_id": "child"},
                delta("可见"),
                delta("答复"),
                stream("content_block_stop", index=1),
                delta(),
                dict(
                    type="assistant",
                    parent_tool_use_id="child",
                    message=dict(content=[dict(type="text", text="private")]),
                ),
                stream("message_stop"),
                block("text"),
                delta(),
                dict(type="result", subtype="success", result="final"),
            ]
        )
        result = await interactive.claude(self.peer, self.session, "fixture", None, self.shown.append)
        self.assertEqual(self.shown, ["可见", "可见答复"])
        self.assertEqual(result, ("final", None))

    async def test_omp_does_not_copy_snapshot_thoughts_or_tool_arguments(self):
        def delta(value="private", kind="text_delta", key="answer", role="assistant"):
            message = dict(role=role, content=[dict(type="text", text="private")])
            return dict(
                type="message_update",
                messageId=key,
                message=message,
                assistantMessageEvent=dict(type=kind, delta=value, partial=message),
            )

        start = dict(type="message_start", messageId="answer", message=dict(role="assistant"))
        end = dict(
            type="message_end",
            messageId="answer",
            message=dict(
                role="assistant",
                content=[dict(type="thinking", text="private"), dict(type="text", text="完成")],
            ),
        )
        self.peer.read = AsyncMock(
            side_effect=[
                delta(),
                start,
                delta(kind="thinking_delta"),
                delta(kind="toolcall_delta"),
                delta(role="user"),
                delta(key="stale"),
                delta("生成"),
                delta("中"),
                end,
                delta(),
                start,
                delta("完"),
                delta("成"),
                end,
                dict(type="prompt_result", id="request", status="completed"),
            ]
        )
        with patch("device.interactive.uuid.uuid4", return_value="request"):
            result = await interactive.omp(self.peer, self.session, "fixture", None, self.shown.append)
        self.assertEqual(self.shown, ["生成", "生成中", "完成", "完", "完成"])
        self.assertEqual(result, ("完成", None))

    def test_preview_keeps_only_latest_visible_window(self):
        preview = interactive.AnswerPreview(self.shown.append)
        preview.reset("only")
        preview.append("only", "x" * 9000)
        preview.append("only", "尾")
        preview.finish("x" * 9000 + "尾")
        self.assertEqual(self.shown, ["x" * 8192, "x" * 8191 + "尾"])


# A tiny interactive app-server checks that the task worker, API and running process
# agree on the same request ID. It deliberately sends a private reasoning item too.
SERVER = """
import json, os, sys
def emit(**event): print(json.dumps(event), flush=True)
def read(): return json.loads(sys.stdin.readline())
def result(req, **payload): emit(id=req['id'], result=payload)
result(read())
read()
req=read()
thread=req['params']['threadId']
result(req,thread={'id':thread,'cwd':os.getcwd(),'status':{'type':'idle'}})
turn=read()
result(turn,turn={'id':'turn'})
emit(method='turn/plan/updated',params={'plan':[{'step':'Read the project','status':'inProgress'}]})
emit(method='item/completed',params={'item':{'type':'reasoning','text':'never forward'}})
emit(method='item/completed',params={'item':{'type':'agentMessage','text':'preparing'}})
emit(id=7,method='item/commandExecution/requestApproval',
     params={'threadId':thread,'turnId':'turn','itemId':'op','command':'git status'})
decision=read()
if decision.get('id')!=7: sys.exit(0)
emit(method='item/completed',params={'item':{'type':'agentMessage','text':decision['result']['decision']}})
emit(method='turn/completed',params={'turn':{'id':'turn','status':'completed'}})
"""


class ManagedTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        self.settings = Settings(projects={"sample": root}, resume=True, directory=root / "files")
        server = root / "fixture.py"
        server.write_text(SERVER)
        path = root / "thread.jsonl"
        meta = dict(id=str(uuid.uuid4()), cwd=str(root), originator="Codex Desktop", source="vscode")
        path.write_text(
            json.dumps(dict(type="session_meta", payload=meta))
            + "\n"
            + json.dumps(dict(type="event_msg", payload=dict(type="task_complete")))
            + "\n"
        )
        os.utime(path, (time.time() - 45,) * 2)
        self.enterContext(patch("device.catalog.roots", return_value={"Codex": root}))
        self.enterContext(patch.dict("device.sessions.COMMANDS", {"Codex App": sys.executable}))
        self.enterContext(
            patch("device.interactive.adapter", return_value=(interactive.codex, ["-u", str(server)]))
        )
        self.app = create_app(root, self.settings)
        self.client = self.enterContext(TestClient(self.app))
        store = self.app.state.store
        invite = store.invite(self.settings, ["sessions", "resume"])
        credentials = store.enroll(invite["code"], "phone")
        self.owner = credentials["id"]
        self.client.headers["Authorization"] = "Bearer " + credentials["token"]
        self.job = str(uuid.uuid4())
        r = self.client.post(
            "/api/tasks", json=dict(id=self.job, thread=str(uuid.uuid4()), prompt="继续 Codex App")
        )
        self.assertEqual(r.status_code, 200, r.text)
        for _ in range(100):
            rows = self.client.get("/api/reviews").json()
            if rows:
                break
            time.sleep(0.035)
        self.assertTrue(rows, self.client.get("/api/tasks/" + self.job).json()["error"])
        self.row = rows[0]
        self.endpoint = f"/api/reviews/{self.row['id']}/reply"

    def test_owned_approval_progress_and_result(self):
        self.assertEqual(
            (self.row["job"], self.row["project"], self.row["tool"]), (self.job, "sample", "Codex App")
        )
        job = self.client.get("/api/tasks/" + self.job).json()
        self.assertEqual(job["result"], "preparing")
        self.assertEqual([s["kind"] for s in job["steps"]], ["plan", "permission"])
        self.assertEqual(job["steps"][0]["detail"], "Read the project")
        self.assertIsNone(job["steps"][1]["detail"])
        self.assertNotIn("never forward", str(job))
        self.client.post(self.endpoint, json={"action": "allow"}).raise_for_status()
        for _ in range(80):
            job = self.client.get("/api/tasks/" + self.job).json()
            if job["state"] == "completed":
                break
            time.sleep(0.05)
        self.assertEqual((job["state"], job["result"]), ("completed", "accept"))
        self.assertEqual(self.client.post(self.endpoint, json={"action": "allow"}).status_code, 409)

    def test_cancellation_closes_active_request(self):
        self.client.post("/api/tasks/" + self.job + "/cancel", json={}).raise_for_status()
        self.assertEqual(self.client.get("/api/reviews").json(), [])
        self.assertEqual(self.client.post(self.endpoint, json={"action": "allow"}).status_code, 409)

    def test_removing_grants_blocks_reply(self):
        self.app.state.store.set_grants(self.owner, {"sessions"})
        self.assertEqual(self.client.post(self.endpoint, json={"action": "allow"}).status_code, 404)
        self.assertEqual(self.client.get("/api/reviews").status_code, 403)
