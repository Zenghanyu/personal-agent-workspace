"""Bounded adapters. Never pass prompt text as a command line or a shell program."""

import asyncio
import contextlib
import json
import os
import signal
import tempfile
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

    try:
        async with asyncio.timeout(timeout):
            output, _, code = await asyncio.gather(read(), send(), proc.wait())
            if code:
                raise ExecutionError("tool_failed")
            return output
    finally:
        if proc.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                if os.name == "posix":
                    os.killpg(proc.pid, signal.SIGTERM)
                else:
                    proc.terminate()
            try:
                await asyncio.wait_for(proc.communicate(), 2)
            except TimeoutError:
                with contextlib.suppress(ProcessLookupError):
                    if os.name == "posix":
                        os.killpg(proc.pid, signal.SIGKILL)
                    else:
                        proc.kill()
                await proc.communicate()


async def ruby(script, payload):
    return json.loads(await command(["ruby", str(CORE / script)], json.dumps(payload).encode()))


async def chat(settings, client, thread, prompt):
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
    payload = {
        "model": "openclaw:paw",
        "user": f"paw-{client}-{thread}",
        "messages": [{"role": "user", "content": prompt}],
    }
    try:
        async with httpx.AsyncClient(timeout=300, trust_env=False, follow_redirects=False) as http:
            response = await http.post(
                f"http://127.0.0.1:{port}/v1/chat/completions",
                headers={"Authorization": f"Bearer {token}"},
                json=payload,
            )
            if response.status_code != 200:
                raise ExecutionError("gateway_refused")
            body = response.json()
            text = body["choices"][0]["message"]["content"]
            usage = body.get("usage") or {}
            tokens = usage.get("total_tokens")
            if not isinstance(text, str) or not text.strip():
                raise ExecutionError("empty_reply")
            if len(text.encode()) > MAX_REPLY:
                raise ExecutionError("output_limit")
            return text, tokens if isinstance(tokens, int) and tokens >= 0 else None
    except httpx.TimeoutException as exc:
        raise ExecutionError("timeout") from exc
    except (ValueError, IndexError, KeyError, TypeError, httpx.HTTPError) as exc:
        raise ExecutionError("gateway_failed") from exc


async def resume(session, prompt):
    with tempfile.TemporaryDirectory(prefix="paw-run-") as directory:
        result = Path(directory) / "final.txt"
        stdout = await command(
            session.argv(result),
            (prompt + "\n").encode(),
            cwd=session.cwd,
            timeout=1800,
            limit=4 * MAX_REPLY,
        )
        if session.tool.startswith("Codex"):
            if result.is_symlink() or not result.is_file() or result.stat().st_size > MAX_REPLY:
                raise ExecutionError("missing_result")
            stdout = result.read_bytes()
        if len(stdout) > MAX_REPLY:
            raise ExecutionError("output_limit")
        text = stdout.decode(errors="replace").strip()
        if not text:
            raise ExecutionError("empty_reply")
        return text, None
