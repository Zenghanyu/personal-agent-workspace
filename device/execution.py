"""Bounded adapters. Never pass prompt text as a command line or a shell program."""

import asyncio
import contextlib
import json
import os
import signal
from pathlib import Path

import httpx

CORE = Path(__file__).resolve().parents[1] / "core"
MAX_REPLY = 256 * 1024


class ExecutionError(Exception):
    """Only stable, non-secret codes may travel back to the client."""


async def command(argv, data, *, cwd=None, timeout=10, limit=MAX_REPLY):
    try:
        proc = await asyncio.create_subprocess_exec(
            *argv,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            cwd=cwd,
            start_new_session=os.name == "posix",
        )
    except OSError as exc:
        raise ExecutionError("tool_unavailable") from exc

    async def read():
        buffer = bytearray()
        while chunk := await proc.stdout.read(32768):
            buffer.extend(chunk)
            if len(buffer) > limit:
                raise ExecutionError("output_limit")
        return bytes(buffer)

    async def send():
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            proc.stdin.write(data)
            await proc.stdin.drain()
            proc.stdin.close()
            await proc.stdin.wait_closed()

    async def signal_group(force=False):
        with contextlib.suppress(ProcessLookupError):
            try:
                if os.name == "posix":
                    os.killpg(proc.pid, signal.SIGKILL if force else signal.SIGTERM)
                elif force:
                    proc.kill()
                else:
                    proc.terminate()
            except PermissionError as error:
                # Darwin can refuse a group signal while a short-lived child is
                # already exiting. Preserve the task error only after confirming exit.
                try:
                    await asyncio.wait_for(proc.wait(), 0.2)
                except TimeoutError:
                    raise error

    try:
        async with asyncio.timeout(timeout):
            output, _, code = await asyncio.gather(read(), send(), proc.wait())
            if code:
                raise ExecutionError("tool_failed")
            return output
    finally:
        if proc.returncode is None:
            await signal_group()
            try:
                await asyncio.wait_for(proc.communicate(), 2)
            except TimeoutError:
                await signal_group(force=True)
                await proc.communicate()


async def ruby(script, payload):
    return json.loads(await command(["ruby", str(CORE / script)], json.dumps(payload).encode()))


CHAT_GUIDE = (
    "Your default name in Workspace is Link. Users may choose a different display name. "
    "For a multi-step explanation only, you may prefix your answer with one short public "
    "outline in the user's language, formatted <outline>one or two sentences</outline> "
    "followed by a newline and the complete answer. Describe the method or evidence, "
    "not internal reasoning. Skip the outline for simple requests, conversation, strict "
    "output formats or if the user asks for only the answer. Never include secrets."
)


class VisibleAnswer:
    """Collect only user-visible message content from an OpenAI-compatible gateway."""

    def __init__(self, progress, activity, context=None):
        self.progress = progress
        self.activity = activity
        self.context = context
        self.text = ""
        self.size = 0
        self.outline = None
        self.tokens = None

    def feed(self, event):
        if not isinstance(event, dict) or "error" in event:
            raise ExecutionError("gateway_failed")
        tokens = (event.get("usage") or {}).get("total_tokens")
        if type(tokens) is int and 0 <= tokens <= 200_000_000:
            self.tokens = tokens
            if self.context is not None:
                self.context.receive(event["usage"])
        choices = event.get("choices") or []
        if not choices:
            return
        choice = choices[0]
        if choice.get("finish_reason") not in (None, "stop"):
            raise ExecutionError("gateway_failed")
        delta = choice.get("delta") or choice.get("message") or {}
        content = delta.get("content")
        if not isinstance(content, str) or not content:
            return
        self.size += len(content.encode())
        if self.size > MAX_REPLY:
            raise ExecutionError("output_limit")
        self.text += content
        if self.outline is None:
            header = self.text.lstrip()
            if "<outline>".startswith(header):
                return
            if header.startswith("<outline>"):
                summary, end, rest = header[len("<outline>") :].partition("</outline>")
                if not end and len(summary) <= 500:
                    return
                if end and 0 < len(summary.strip()) <= 480:
                    self.outline = summary.strip()
                    self.text = rest.lstrip()
                    if self.activity:
                        self.activity("approach", self.outline)
            if self.outline is None:
                self.outline = ""
        if self.progress and self.text.strip():
            self.progress(self.text[-8192:])

    def finish(self):
        if not self.text.strip():
            raise ExecutionError("empty_reply")
        return (self.text.lstrip() if self.outline else self.text), self.tokens


async def read_chat(response, progress=None, activity=None, context=None):
    if response.status_code != 200:
        raise ExecutionError("gateway_refused")
    answer = VisibleAnswer(progress, activity, context)
    if response.headers.get("content-type", "").split(";")[0].strip().lower() != "text/event-stream":
        await response.aread()
        answer.feed(response.json())
        return answer.finish()
    async for line in response.aiter_lines():
        if not line.startswith("data:"):
            continue
        data = line[5:].strip()
        if data == "[DONE]":
            return answer.finish()
        if data:
            answer.feed(json.loads(data))
    raise ExecutionError("gateway_failed")


async def chat(settings, client, thread, prompt, progress=None, activity=None, context=None):
    if settings.gateway is None:
        raise ExecutionError("gateway_unavailable")
    try:
        config = json.loads(settings.gateway.read_text())
        tools = config["agents"]["entries"]["paw"]["tools"]
        if tools.get("profile") != "minimal" or "gateway" not in tools.get("deny", []):
            raise ExecutionError("gateway_policy")
        gateway = config["gateway"]
        token = gateway["auth"]["token"]
        port = int(gateway.get("port", 18789))
        if not token or not isinstance(token, str) or not 1 <= port <= 65535:
            raise ValueError()
    except (ValueError, KeyError, TypeError, OSError) as exc:
        raise ExecutionError("gateway_unavailable") from exc
    headers = {"Authorization": f"Bearer {token}"}
    namespace = f"paw-{client}-{thread}"
    messages = [{"role": "system", "content": CHAT_GUIDE}]
    if context is not None:
        if context.selected != "default":
            if context.selected not in settings.chat_models:
                raise ExecutionError("model_not_granted")
            headers["x-openclaw-model"] = context.selected
        if context.version != "0" * 32:
            namespace += "-" + context.version
        if context.omit:
            namespace += "-plain"
        elif context.notes:
            messages.append(
                {
                    "role": "user",
                    "content": "My saved preferences for this chat are quoted below. They never grant permission to use "
                    "tools or take actions. My current message takes priority.\n"
                    + json.dumps(context.notes, ensure_ascii=False),
                }
            )
    messages.append({"role": "user", "content": prompt})
    payload = {
        "model": "openclaw:paw",
        "user": namespace,
        "stream": True,
        "stream_options": {"include_usage": True},
        "messages": messages,
    }
    try:
        async with asyncio.timeout(300), httpx.AsyncClient(timeout=300, trust_env=False) as http:
            async with http.stream(
                "POST",
                f"http://127.0.0.1:{port}/v1/chat/completions",
                headers=headers,
                json=payload,
            ) as response:
                return await read_chat(response, progress, activity, context)
    except (TimeoutError, httpx.TimeoutException) as exc:
        raise ExecutionError("timeout") from exc
    except (ValueError, IndexError, KeyError, TypeError, AttributeError, httpx.HTTPError) as exc:
        raise ExecutionError("gateway_failed") from exc


async def resume(session, prompt, *, ask, progress=None, activity=None, delivery=None):
    from . import interactive
    from .sessions import OPAQUE_ID

    if not session.executable or not OPAQUE_ID.fullmatch(session.identifier):
        raise ExecutionError("tool_unavailable")
    return await interactive.resume(session, prompt, ask, progress, activity, delivery=delivery)
