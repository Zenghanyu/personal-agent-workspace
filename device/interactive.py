"""Isolated, typed stdio clients for Workspace-owned continuations."""

import asyncio
import contextlib
import json
import os
import signal
import uuid
from pathlib import Path

from .agent_questions import acp_request, claude_request, codex_request, omp_request
from .execution import MAX_REPLY, ExecutionError
from .sessions import agent_path


class Channel:
    """Read events while a person is deciding. Withdrawal closes the corresponding card."""

    def __init__(self, proc):
        self.proc = proc
        self.waiters = {}
        self.failure = None

    async def send(self, payload):
        data = (json.dumps(payload, ensure_ascii=False) + "\n").encode()
        self.proc.stdin.write(data)
        await asyncio.wait_for(self.proc.stdin.drain(), 10)

    async def read(self):
        try:
            line = await self.proc.stdout.readline()
        except ValueError as exc:
            raise ExecutionError("output_limit") from exc
        if self.failure or not line:
            raise ExecutionError("tool_failed")
        event = json.loads(line)
        if not isinstance(event, dict):
            raise ExecutionError("tool_failed")
        return event

    def start(self, key, respond):
        if key in self.waiters or len(self.waiters) >= 20:
            raise ExecutionError("tool_protocol")

        async def handle():
            try:
                await self.send(await respond())
            except Exception:
                self.failure = True
                with contextlib.suppress(ProcessLookupError):
                    self.proc.terminate()
            finally:
                self.waiters.pop(key, None)

        self.waiters[key] = asyncio.create_task(handle())

    def withdraw(self, key):
        task = self.waiters.get(key)
        if task:
            task.cancel()

    async def close(self):
        tasks = list(self.waiters.values())
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        self.proc.stdin.close()
        # Give the provider time to flush its own transcript before stopping it.
        drain = asyncio.create_task(self.discard())
        try:
            try:
                await asyncio.wait_for(self.proc.wait(), 2)
            except TimeoutError:
                with contextlib.suppress(ProcessLookupError):
                    if os.name == "posix":
                        os.killpg(self.proc.pid, signal.SIGTERM)
                    else:
                        self.proc.terminate()
                try:
                    await asyncio.wait_for(self.proc.wait(), 2)
                except TimeoutError:
                    with contextlib.suppress(ProcessLookupError):
                        if os.name == "posix":
                            os.killpg(self.proc.pid, signal.SIGKILL)
                        else:
                            self.proc.kill()
                    await self.proc.wait()
        finally:
            drain.cancel()
            await asyncio.gather(drain, return_exceptions=True)

    async def discard(self):
        while await self.proc.stdout.read(65536):
            pass

    async def call(self, method, params, *, rpc=False):
        code = str(uuid.uuid4())
        body = {"id": code, "method": method, "params": params}
        if rpc:
            body["jsonrpc"] = "2.0"
        await self.send(body)
        while True:
            event = await self.read()
            if "method" in event:
                if "id" in event:
                    raise ExecutionError("tool_protocol")
                continue
            if event.get("id") == code:
                if "error" in event:
                    raise ExecutionError("tool_failed")
                return event["result"]


class AnswerPreview:
    """Only the current public message is eligible. Deltas never determine the final result."""

    def __init__(self, progress):
        self.progress = progress
        self.reset()

    def reset(self, key=None):
        self.key = key
        self.text = ""

    def append(self, key, delta):
        if (
            not self.progress
            or self.key is None
            or type(key) is not type(self.key)
            or key != self.key
            or not isinstance(delta, str)
            or not delta
        ):
            return
        self.text = (self.text + delta)[-8192:]
        self.progress(self.text)

    def finish(self, text):
        if self.progress and isinstance(text, str) and text and text[-8192:] != self.text:
            self.progress(text[-8192:])
        self.reset()


def reply(text, tokens=None):
    if not isinstance(text, str) or not text.strip():
        raise ExecutionError("empty_reply")
    if len(text.encode()) > MAX_REPLY:
        raise ExecutionError("output_limit")
    return text.strip(), tokens if isinstance(tokens, int) and tokens >= 0 else None


async def codex(peer, session, prompt, ask, progress, activity=None):
    await peer.call(
        "initialize",
        dict(
            clientInfo=dict(name="workspace_mobile", title="Workspace", version="1.0"),
            capabilities=dict(experimentalApi=True),
        ),
    )
    await peer.send(dict(method="initialized", params={}))
    thread = (await peer.call("thread/resume", dict(threadId=session.identifier, excludeTurns=True)))[
        "thread"
    ]
    if thread.get("id") != session.identifier or Path(thread["cwd"]).resolve() != session.cwd:
        raise ExecutionError("session_changed")
    if thread.get("status", {}).get("type") == "active":
        raise ExecutionError("session_busy")
    turn = (
        await peer.call(
            "turn/start", dict(threadId=session.identifier, input=[dict(type="text", text=prompt)])
        )
    )["turn"]
    turn_id = turn["id"]
    message = ""
    tokens = None
    operations = {}
    preview = AnswerPreview(progress)

    async def answer(identifier, method, params):
        result = await codex_request(ask, method, params, operations.get(params.get("itemId"), {}))
        if result is None:
            return {"id": identifier, "error": {"code": -32601, "message": "Unsupported request"}}
        return {"id": identifier, "result": result}

    try:
        while True:
            event = await peer.read()
            method = event.get("method")
            params = event.get("params") or {}
            if (
                params.get("threadId", session.identifier) != session.identifier
                or params.get("turnId", turn_id) != turn_id
            ):
                if "id" in event:
                    raise ExecutionError("session_changed")
                continue
            if method == "serverRequest/resolved":
                peer.withdraw(params["requestId"])
            elif "id" in event:
                peer.start(event["id"], lambda i=event["id"], m=method, p=params: answer(i, m, p))
            elif method == "turn/plan/updated" and activity:
                for step in params.get("plan") or []:
                    if isinstance(step, dict) and step.get("status") == "inProgress":
                        activity("plan", step.get("step"))
            elif method == "item/started":
                item = params["item"]
                if item["type"] == "agentMessage":
                    if isinstance(item.get("id"), str) and item["id"]:
                        preview.reset(item["id"])
                elif item["type"] in ("commandExecution", "fileChange"):
                    operations[item["id"]] = item
                    if activity:
                        activity("command" if item["type"] == "commandExecution" else "edit")
                elif activity and item["type"] in ("mcpToolCall", "webSearch", "dynamicToolCall"):
                    activity("search" if item["type"] == "webSearch" else "tool")
            elif method == "item/agentMessage/delta":
                if params.get("threadId") == session.identifier and params.get("turnId") == turn_id:
                    preview.append(params.get("itemId"), params.get("delta"))
            elif method == "item/completed":
                item = params["item"]
                operations.pop(item.get("id"), None)
                if item["type"] == "agentMessage":
                    message = item.get("text", "")
                    preview.finish(message)
            elif method == "thread/tokenUsage/updated":
                tokens = ((params.get("tokenUsage") or {}).get("last") or {}).get("totalTokens")
            elif method == "turn/completed" and params["turn"]["id"] == turn_id:
                if params["turn"]["status"] != "completed":
                    raise ExecutionError("tool_failed")
                return reply(message, tokens)
    except asyncio.CancelledError:
        with contextlib.suppress(OSError, TimeoutError):
            await peer.send(
                dict(
                    id="stop",
                    method="turn/interrupt",
                    params=dict(threadId=session.identifier, turnId=turn_id),
                )
            )
        raise


class ClaudePreview(AnswerPreview):
    def __init__(self, progress):
        super().__init__(progress)
        self.assistant = False

    def consume(self, event):
        if not isinstance(event, dict):
            return
        kind, index = event.get("type"), event.get("index")
        if kind in ("message_start", "message_stop"):
            message = event.get("message")
            self.assistant = (
                kind == "message_start"
                and isinstance(message, dict)
                and message.get("role") == "assistant"
            )
            self.reset()
        elif self.assistant and type(index) is int and index >= 0:
            if kind == "content_block_start":
                block = event.get("content_block")
                self.reset()
                if isinstance(block, dict) and block.get("type") == "text":
                    self.reset(index)
                    self.append(index, block.get("text"))
            elif kind == "content_block_delta":
                delta = event.get("delta")
                if isinstance(delta, dict) and delta.get("type") == "text_delta":
                    self.append(index, delta.get("text"))
            elif kind == "content_block_stop" and index == self.key:
                self.reset()


async def claude(peer, session, prompt, ask, progress, activity=None):
    async def answer(control):
        result = await claude_request(ask, control["request"])
        return dict(
            type="control_response",
            response=dict(subtype="success", request_id=control["request_id"], response=result),
        )

    preview = ClaudePreview(progress)
    await peer.send(
        dict(
            type="user",
            message=dict(role="user", content=prompt),
            session_id=session.identifier,
            parent_tool_use_id=None,
        )
    )
    while True:
        event = await peer.read()
        if event.get("session_id", session.identifier) != session.identifier:
            raise ExecutionError("session_changed")
        kind = event.get("type")
        if kind == "control_request":
            peer.start(event["request_id"], lambda e=event: answer(e))
        elif kind == "control_cancel_request":
            peer.withdraw(event["request_id"])
        elif kind == "stream_event" and event.get("parent_tool_use_id") is None:
            if event.get("session_id") == session.identifier:
                preview.consume(event.get("event"))
        elif kind == "assistant" and event.get("parent_tool_use_id") is None:
            for block in event.get("message", {}).get("content", []):
                if isinstance(block, dict) and block.get("type") == "text":
                    preview.finish(block.get("text"))
                elif activity and isinstance(block, dict) and block.get("type") == "tool_use":
                    activity(
                        {
                            "Read": "read",
                            "Edit": "edit",
                            "Write": "edit",
                            "Bash": "command",
                            "Grep": "search",
                            "Glob": "search",
                        }.get(block.get("name"), "tool")
                    )
        elif kind == "result":
            if event.get("is_error") or event.get("subtype") != "success":
                raise ExecutionError("tool_failed")
            usage = event.get("usage") or {}
            tokens = sum(
                usage.get(k, 0)
                for k in (
                    "input_tokens",
                    "output_tokens",
                    "cache_read_input_tokens",
                    "cache_creation_input_tokens",
                )
            )
            return reply(event.get("result"), tokens or None)


async def omp(peer, session, prompt, ask, progress, activity=None):
    code = str(uuid.uuid4())

    async def answer(event):
        return dict(type="extension_ui_response", id=event["id"], **await omp_request(ask, event))

    await peer.send(dict(type="set_ask_dialog", id="questions", enabled=True))
    await peer.send(dict(type="prompt", id=code, message=prompt))
    text = ""
    tokens = None
    waiting = False
    preview = AnswerPreview(progress)
    while True:
        event = await peer.read()
        kind = event.get("type")
        if kind == "extension_ui_request":
            if event.get("method") == "cancel":
                peer.withdraw(event.get("targetId"))
            elif event.get("method") in ("confirm", "input", "select", "ask", "editor", "form"):
                peer.start(event["id"], lambda e=event: answer(e))
        elif kind == "response" and event.get("id") == code and not event.get("success"):
            raise ExecutionError("tool_failed")
        elif kind == "tool_execution_start" and activity:
            activity("tool")
        elif kind == "message_start":
            message = event.get("message")
            key = event.get("messageId")
            preview.reset()
            if (
                isinstance(message, dict)
                and message.get("role") == "assistant"
                and isinstance(key, str)
                and key
            ):
                preview.reset(key)
        elif kind == "message_update":
            message, delta = event.get("message"), event.get("assistantMessageEvent")
            if (
                isinstance(message, dict)
                and message.get("role") == "assistant"
                and isinstance(delta, dict)
                and delta.get("type") == "text_delta"
            ):
                preview.append(event.get("messageId"), delta.get("delta"))
        elif kind == "message_end" and event.get("message", {}).get("role") == "assistant":
            message = event["message"]
            content = "".join(
                c.get("text", "")
                for c in message.get("content", [])
                if isinstance(c, dict) and c.get("type") == "text"
            )
            if content:
                text = content
            preview.finish(content)
            tokens = (message.get("usage") or {}).get("totalTokens")
        elif kind == "prompt_result" and event.get("id") == code:
            if event.get("status") != "completed":
                raise ExecutionError("tool_failed")
            if event.get("sessionSettled", True):
                return reply(text, tokens)
            waiting = True
        elif kind == "session_settled" and waiting:
            return reply(text, tokens)


async def deepseek(peer, session, prompt, ask, progress, activity=None):
    identity = session.identifier
    await peer.call("initialize", dict(protocolVersion=1, clientCapabilities={}), rpc=True)
    await peer.call(
        "session/resume", dict(sessionId=identity, cwd=str(session.cwd), mcpServers=[]), rpc=True
    )
    code = str(uuid.uuid4())
    await peer.send(
        dict(
            jsonrpc="2.0",
            id=code,
            method="session/prompt",
            params=dict(sessionId=identity, prompt=[dict(type="text", text=prompt)]),
        )
    )
    output = ""
    tools = {}

    async def answer(event, params):
        key = params.get("toolCall", {}).get("toolCallId")
        result = await acp_request(ask, params, tools.get(key, {}))
        return dict(jsonrpc="2.0", id=event["id"], result=result)

    while True:
        event = await peer.read()
        params = event.get("params") or {}
        if params.get("sessionId", identity) != identity:
            raise ExecutionError("session_changed")
        method = event.get("method")
        if method == "session/update":
            update = params["update"]
            kind = update.get("sessionUpdate")
            if kind == "tool_call":
                tools[update["toolCallId"]] = update
                if activity:
                    activity(
                        {"read": "read", "edit": "edit", "execute": "command", "search": "search"}.get(
                            update.get("kind"), "tool"
                        )
                    )
            if kind == "tool_call_update":
                tools.pop(update.get("toolCallId"), None)
            if kind == "agent_message_chunk":
                content = update.get("content", {})
                if content.get("type") == "text":
                    output += content["text"]
                    if len(output) > MAX_REPLY:
                        raise ExecutionError("output_limit")
                    if progress:
                        progress(output)
        elif method == "session/request_permission":
            peer.start(event["id"], lambda e=event, p=params: answer(e, p))
        elif method and "id" in event:
            await peer.send(
                dict(
                    jsonrpc="2.0", id=event["id"], error=dict(code=-32601, message="Unsupported request")
                )
            )
        elif event.get("id") == code:
            if (event.get("result") or {}).get("stopReason") != "end_turn":
                raise ExecutionError("tool_failed")
            return reply(output)


def adapter(session):
    if session.tool.startswith("Codex"):
        return codex, [
            "app-server",
            "--listen",
            "stdio://",
            "-c",
            "features.default_mode_request_user_input=true",
        ]
    if session.tool == "Claude Code":
        return claude, [
            "--print",
            "--verbose",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--include-partial-messages",
            "--permission-prompt-tool",
            "stdio",
            "--resume",
            session.identifier,
        ]
    if session.tool == "OMP":
        return omp, ["--mode=rpc", f"--resume={session.path}"]
    if session.tool == "DeepSeek Harness":
        return deepseek, ["--profile", "acp"]
    raise ExecutionError("tool_unavailable")


async def resume(session, prompt, ask, progress=None, activity=None, *, delivery=None):
    handler, args = adapter(session)
    environment = {**os.environ, "PATH": agent_path(), "PAW_MANAGED_SESSION": "1"}
    environment.pop("PAW_DELIVERY_DIR", None)
    if delivery is not None:
        environment["PAW_DELIVERY_DIR"] = str(delivery)
        prompt += (
            "\n\n[Workspace 手机交付] 仅当用户要求生成成品时，请将本次任务的最终成品另存一份到"
            "环境变量 PAW_DELIVERY_DIR 指向的目录顶层，供发起任务的手机接收。"
            "不要复制项目目录、凭据、链接或中间文件。无需交付时保持目录为空。"
            "沿用原有权限，无法写入时请说明。回复中只需给出文件名，不要包含该目录路径。"
        )
    try:
        proc = await asyncio.create_subprocess_exec(
            session.executable,
            *args,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            limit=8 * 1024**2,
            env=environment,
            cwd=session.cwd,
            start_new_session=os.name == "posix",
        )
    except OSError as exc:
        raise ExecutionError("tool_unavailable") from exc
    peer = Channel(proc)
    try:
        async with asyncio.timeout(1800):
            return await handler(peer, session, prompt, ask, progress, activity)
    except (ValueError, KeyError, OSError, TypeError, RecursionError, AttributeError) as exc:
        raise ExecutionError("tool_protocol") from exc
    finally:
        await peer.close()
