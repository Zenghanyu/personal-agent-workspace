"""On-demand public answers for separately authorized sessions. No transcripts or caching."""

import asyncio
import json
import os
import re
import sqlite3
import stat
from contextlib import closing, contextmanager
from pathlib import Path

from fastapi import APIRouter, Depends, HTTPException, Request

from . import catalog
from .access import authenticated, requires
from .monitor import SENSITIVE
from .reviews import PRIVATE

router = APIRouter()
GRANTS = {"sessions", "replies"}
MAX_EVENT = 256 * 1024
MAX_REPLY = 3000
MAX_REPLIES = 3
BLOCKED = re.compile(
    r"(?i)(?:<\s*/?(?:think|analysis|reasoning|internal|private)\b|"
    r"(?:/Users/|/home/|/root/|[a-z]:[\\/]Users[\\/])|"
    r"密码|口令|密钥|令牌|验证码|(?:\d{1,3}\.){3}\d{1,3})"
)


def visible_text(tool, row):
    """Only known completed assistant formats. Never stringify arbitrary blocks."""
    if row.get("isSidechain") or row.get("isMeta") or row.get("parentSession"):
        return None
    if tool in ("Codex App", "Codex CLI"):
        payload = row.get("payload")
        if (
            row.get("type") == "event_msg"
            and isinstance(payload, dict)
            and payload.get("type") == "task_complete"
        ):
            value = payload.get("last_agent_message")
            return value if isinstance(value, str) else None
        return None
    message = row.get("message")
    if not isinstance(message, dict) or message.get("role") != "assistant":
        return None
    if tool == "Claude Code":
        if row.get("type") != "assistant" or message.get("stop_reason") not in (
            "end_turn",
            "stop_sequence",
        ):
            return None
    elif tool == "OMP":
        if row.get("type") != "message" or message.get("stopReason") != "stop":
            return None
    elif tool == "DeepSeek Harness":
        if row.get("type") != "assistant/message" or row.get("interrupted"):
            return None
    else:
        return None
    blocks = message.get("content")
    if not isinstance(blocks, list):
        return None
    text = "\n".join(
        block["text"]
        for block in blocks
        if isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str)
    )
    return text or None


def read_object(data):
    try:
        value = json.loads(data)
    except (ValueError, RecursionError):
        return {}
    return value if isinstance(value, dict) else {}


def answers(session, rows):
    # Rows arrive newest first. For DeepSeek, only consume the last message
    # of a completed turn, never an intermediate tool call or a previous attempt.
    completed = set()
    results = []
    hidden = False
    for row in rows:
        if session.tool == "DeepSeek Harness":
            if not isinstance(row.get("type"), str):
                break
            if row["type"] not in ("assistant/message", "turn/end"):
                continue
            data = row.get("data")
            if not isinstance(data, dict) or type(data.get("turn")) is not int:
                break
            turn = data["turn"]
            if row["type"] == "turn/end":
                completed.discard(turn)
                if data.get("reason") == {"kind": "completed"}:
                    completed.add(turn)
                continue
            if row.get("type") != "assistant/message" or turn not in completed:
                continue
            completed.remove(turn)
            row = {**data, "type": "assistant/message"}
        if session.tool == "Claude Code":
            if row.get("sessionId") != session.identifier or not same_folder(
                row.get("cwd"), session.cwd
            ):
                continue
        value = visible_text(session.tool, row)
        if not value or not value.strip():
            continue
        # Check the entire message before deciding whether any part may travel.
        if (
            len(value) > MAX_REPLY
            or PRIVATE.search(value)
            or SENSITIVE.search(value)
            or BLOCKED.search(value)
            or any(not c.isprintable() and c not in "\t\n\r" for c in value)
        ):
            hidden = True
            continue
        results.append(value.strip())
        if len(results) == MAX_REPLIES:
            break
    return dict(
        ref=session.ref, project=session.project, tool=session.tool, messages=results, hidden=hidden
    )


def same_folder(candidate, expected):
    return (
        isinstance(candidate, str)
        and Path(candidate).is_absolute()
        and Path(candidate).resolve(strict=True) == expected
    )


def checked_source(session, settings):
    project = settings.projects.get(session.project)
    if (
        not project
        or project.is_symlink()
        or not session.cwd.is_relative_to(project.resolve(strict=True))
    ):
        raise ValueError("permission_changed")
    provider = "Codex" if session.tool.startswith("Codex") else session.tool
    path = session.path
    root = catalog.roots()[provider].resolve(strict=True)
    if (
        path.is_symlink()
        or (os.name == "nt" and path.is_junction())
        or "subagents" in path.parts
        or not path.resolve(strict=True).is_relative_to(root)
    ):
        raise ValueError("invalid_source")
    info = path.stat(follow_symlinks=False)
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_nlink != 1
        or (os.name == "posix" and info.st_uid != os.geteuid())
    ):
        raise ValueError("invalid_source")
    return provider, info


@contextmanager
def open_source(path):
    if os.name == "nt":
        from .windows_files import open_file

        with open_file(path.parent, path.name) as (stream, info):
            yield stream, info
        return
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as stream:
        yield stream, os.fstat(fd)


def file_rows(session, provider, original):
    path = session.path
    with open_source(path) as (stream, info):
        if not os.path.samestat(original, info) or info.st_nlink != 1:
            raise ValueError("source_changed")
        compressed = path.suffix == ".zstd"
        limit = 2 * 1024 * 1024 if compressed else 128 * 1024
        prefix = stream.read(limit)
        if compressed:
            prefix = catalog.compressed_events(prefix, tail=False)
        header = (read_object(line) for line in prefix.split(b"\n", 16)[:16])
        tag = catalog.describe_rows(provider, path, header)
        if (
            not tag
            or tag[:2] != (session.tool, session.identifier)
            or not same_folder(tag[2], session.cwd)
        ):
            raise ValueError("session_changed")
        limit = 2 * 1024 * 1024 if compressed else 512 * 1024
        offset = max(0, info.st_size - limit)
        stream.seek(offset)
        data = stream.read(limit)
        if compressed:
            data = catalog.compressed_events(data, tail=True)
        elif offset:
            data = data.partition(b"\n")[2]
    # A final unterminated JSONL row can still be in the process of being written.
    lines = data.rsplit(b"\n", 129)[:-1][-128:]
    for line in reversed(lines):
        # A missing final event must not make an earlier tool step look final.
        yield read_object(line) if len(line) <= MAX_EVENT else {}


def segment_rows(session):
    with closing(
        sqlite3.connect(session.path.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.2)
    ) as db:
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        db.setlimit(sqlite3.SQLITE_LIMIT_LENGTH, 2 * 1024 * 1024)
        db.execute("BEGIN")
        record = db.execute(
            "SELECT head_segment_id,cwd FROM sessions WHERE session_id=? AND parent_session IS NULL",
            (session.identifier,),
        ).fetchone()
        if not record or not same_folder(record[1], session.cwd):
            raise ValueError("session_changed")
        total = 0
        for kind, codec, raw in db.execute(
            """SELECT type,codec, CASE WHEN length(CAST(data AS BLOB)) <= ? THEN data END
               FROM events WHERE segment_id=? AND type IN ('assistant/message','turn/end')
               ORDER BY seq DESC LIMIT 32""",
            (MAX_EVENT, record[0]),
        ):
            if codec == 1 and isinstance(raw, bytes):
                raw = catalog.decode_zstd(raw, MAX_EVENT)
            elif codec != 0 or not isinstance(raw, str):
                break
            total += len(raw)
            if not raw or len(raw) > MAX_EVENT or total > 2 * 1024 * 1024:
                break
            yield dict(type=kind, data=read_object(raw))


def load_replies(session, settings):
    provider, original = checked_source(session, settings)
    if session.path.suffix == ".sqlite" and provider == "DeepSeek Harness":
        rows = segment_rows(session)
    else:
        rows = file_rows(session, provider, original)
    with closing(rows):
        result = answers(session, rows)
    _, current = checked_source(session, settings)
    if not os.path.samestat(original, current):
        raise ValueError("source_changed")
    return result


@router.get("/api/sessions/{ref}/replies")
async def recent_replies(ref: str, request: Request, client=Depends(requires("replies"))):
    if not GRANTS <= set(client["grants"]):
        raise HTTPException(403, "permission_denied")
    if not re.fullmatch("[a-f0-9]{32}", ref):
        raise HTTPException(404, "session_missing")
    state = request.app.state
    session = (await state.catalog.refresh()).get(ref)
    if not session:
        raise HTTPException(404, "session_missing")
    try:
        result = await asyncio.to_thread(load_replies, session, state.settings)
    except (KeyError, OSError, ValueError, RuntimeError, sqlite3.Error):
        raise HTTPException(409, "replies_unavailable") from None
    latest = authenticated(request)
    if latest["id"] != client["id"] or not GRANTS <= set(latest["grants"]):
        raise HTTPException(403, "permission_denied")
    return result
