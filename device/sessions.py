"""Read only the metadata necessary to route work within configured projects."""

import asyncio
import hashlib
import json
import os
import re
import shutil
import sqlite3
import sys
import time
from contextlib import closing
from dataclasses import dataclass, field
from pathlib import Path

from fastapi import APIRouter, Depends, HTTPException, Request

from . import catalog
from .access import authenticated, requires
from .config import current_project

COMMANDS = dict(zip(catalog.TOOLS, ("codex", "codex", "claude", "omp", "dsh"), strict=True))
OPAQUE_ID = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}")
UUID_ID = re.compile(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
router = APIRouter()


def agent_path():
    """Finder can omit the agent and the interpreter named by its shebang."""
    search = os.environ.get("PATH", os.defpath)
    if sys.platform != "darwin":
        return search
    home = Path.home()
    paths = [home / ".local/bin", home / ".bun/bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin")]
    return os.pathsep.join(dict.fromkeys([*filter(None, search.split(os.pathsep)), *map(str, paths)]))


def agent_command(tool):
    command = COMMANDS[tool]
    search = agent_path()
    if sys.platform == "darwin" and command == "codex":
        search += os.pathsep + "/Applications/Codex.app/Contents/Resources"
    found = shutil.which(command, path=search)
    if found and sys.platform == "darwin" and Path(found).is_file():
        try:
            with open(found, "rb") as executable:
                line = executable.readline(96).strip()
            for runtime in ("bun", "node"):
                if line == f"#!/usr/bin/env {runtime}".encode() and not shutil.which(
                    runtime, path=search
                ):
                    return None
        except OSError:
            return None
    return found


def tail(path):
    if path.suffix == ".zstd":
        data = catalog.compressed(path, tail=True)
    else:
        with path.open("rb") as file:
            file.seek(max(0, os.fstat(file.fileno()).st_size - 192 * 1024))
            data = file.read(192 * 1024)
    # The writer may have stopped mid-append for longer than the busy grace
    # period. Never look through a torn row to a previous turn's completion.
    if not data.endswith(b"\n"):
        return
    for line in reversed(data.rsplit(b"\n", 129)[:-1][-128:]):
        try:
            row = json.loads(line)
        except (ValueError, RecursionError):
            return
        if not isinstance(row, dict) or not isinstance(row.get("type"), str):
            return
        yield row


TERMINAL = ("end", "stopped", "failed")
MAX_STEPS = 5


def event_kind(tool, row):
    """Map only structural events to a fixed vocabulary. Never return data from the transcript."""
    kind = row.get("type")
    if not isinstance(kind, str):
        return "unknown"
    if tool in ("Codex App", "Codex CLI"):
        payload = row.get("payload")
        if not isinstance(payload, dict):
            return "unknown" if kind in ("event_msg", "response_item") else None
        event = payload.get("type")
        if not isinstance(event, str):
            return "unknown"
        if kind == "event_msg":
            return {
                "task_complete": "end",
                "turn_aborted": "stopped",
                "task_started": "start",
                "user_message": "request",
                "agent_message": "reply",
            }.get(event)
        if kind == "response_item":
            if event in ("function_call", "custom_tool_call", "web_search_call"):
                return "tool"
            if event in ("function_call_output", "custom_tool_call_output"):
                return "result"
            if event == "message":
                if payload.get("role") == "assistant":
                    return "reply"
                return "request" if payload.get("role") == "user" else "busy"
    elif tool == "DeepSeek Harness":
        return {
            "turn/end": "end",
            "turn/start": "start",
            "user/message": "request",
            "step/start": "step",
            "assistant/message": "reply",
        }.get(kind)
    elif tool == "Claude Code" and kind in ("user", "assistant"):
        message = row.get("message")
        if not isinstance(message, dict):
            return "busy" if kind == "user" else "unknown"
        if kind == "user":
            blocks = message.get("content")
            if isinstance(blocks, list) and any(
                isinstance(block, dict) and block.get("type") == "tool_result" for block in blocks
            ):
                return "result"
            return "request"
        reason = message.get("stop_reason")
        if reason in ("end_turn", "stop_sequence"):
            return "end"
        return "tool" if reason == "tool_use" else "busy"
    elif tool == "OMP" and kind == "message":
        message = row.get("message")
        if not isinstance(message, dict):
            return "unknown"
        role = message.get("role")
        if role == "assistant":
            reason = message.get("stopReason")
            if reason == "stop":
                return "end"
            if reason == "error":
                return "failed"
            if reason == "aborted":
                return "stopped"
            if reason == "toolUse":
                return "tool"
        if role == "user":
            return "request"
        return "result" if role == "toolResult" else "busy"
    return None


def recent_activity(tool, rows, identifier=None, cwd=None):
    """Read newest first. Only an explicit ending may unlock the session."""
    state = "unknown"
    steps = []
    for row in rows:
        event = event_kind(tool, row)
        if event is None:
            continue
        if event == "unknown" or row.get("isSidechain") or row.get("parentSession"):
            break
        if tool == "Claude Code" and identifier is not None:
            if row.get("sessionId") != identifier or row.get("cwd") != cwd:
                break
        if state == "unknown":
            state = "idle" if event in TERMINAL else "busy"
        elif event in TERMINAL:
            break
        if event == "busy":
            # An internal or unsupported message is not a public progress marker.
            break
        if not steps or steps[-1] != event:
            steps.append(event)
        if event in ("request", "start") or len(steps) >= MAX_STEPS:
            break
    return state, tuple(reversed(steps))


def latest_state(tool, rows):
    return recent_activity(tool, rows)[0]


def deepseek_activity(path, identifier):
    # The latest turn must be on this session's own segment, not a sibling or parent.
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0.2)) as db:
        rows = db.execute(
            """SELECT e.type,e.time FROM sessions AS s JOIN events AS e
               ON e.segment_id=s.head_segment_id WHERE s.session_id=? ORDER BY e.seq DESC LIMIT 128""",
            (identifier,),
        ).fetchall()
    state, activity = recent_activity("DeepSeek Harness", (dict(type=r[0]) for r in rows))
    return state, activity, rows[0][1] / 1000 if rows else 0


@dataclass(frozen=True)
class Session:
    ref: str
    tool: str
    project: str
    updated: float
    state: str
    identifier: str
    cwd: Path
    path: Path
    executable: str | None
    activity: tuple[str, ...] = field(default=(), compare=False)

    def public(self, writable, active=False):
        state = "busy" if active else self.state
        return dict(
            ref=self.ref,
            tool=self.tool,
            project=self.project,
            updated=self.updated,
            state=state,
            resumable=bool(writable and state == "idle" and self.executable),
            canWaitForIdle=bool(writable and state == "busy" and self.executable),
        )


def scan(settings, roots=None):
    # Resolve both sides before comparison. Do not trust a cwd from session JSON.
    projects = []
    for name, folder in settings.projects.items():
        if current_project(folder):
            projects.append((name, folder))
    projects.sort(key=lambda pair: len(pair[1].parts), reverse=True)
    if not projects:
        return {}
    sessions = {}
    commands = {}
    for entry in catalog.records(catalog.roots() if roots is None else roots):
        identifier = entry["id"]
        tool, path, updated = entry["tool"], entry["path"], entry["updated"]
        if not OPAQUE_ID.fullmatch(identifier) or not isinstance(entry["cwd"], str):
            continue
        try:
            if not Path(entry["cwd"]).is_absolute():
                continue
            cwd = Path(entry["cwd"]).resolve(strict=True)
            project = next((name for name, root in projects if cwd.is_relative_to(root)), None)
            if project is None or not cwd.is_dir():
                continue
            if path.suffix == ".sqlite":
                state, activity, event_time = deepseek_activity(path.absolute(), identifier)
                updated = max(updated, event_time)
            else:
                state, activity = recent_activity(tool, tail(path), identifier, entry["cwd"])
        except (OSError, ValueError, RuntimeError, TypeError, sqlite3.Error):
            continue
        if time.time() - updated < 3:
            if state != "busy":
                activity = ()
            state = "busy"
        if tool not in commands:
            commands[tool] = agent_command(tool)
        executable = commands[tool]
        if tool in ("Codex App", "Codex CLI", "Claude Code") and not UUID_ID.fullmatch(identifier):
            executable = None
        ref = hashlib.sha256(f"{settings.id}:{tool}:{identifier}".encode()).hexdigest()[:32]
        sessions[ref] = Session(
            ref, tool, project, updated, state, identifier, cwd, path, executable, activity
        )
    return dict(sorted(sessions.items(), key=lambda item: -item[1].updated))


class Catalog:
    """Coalesce simultaneous refreshes, but always rescan before taking a write lease."""

    def __init__(self, settings):
        self.settings = settings
        self.lock = asyncio.Lock()
        self.entries = {}
        self.scanned = 0
        self.scanned_projects = None
        self.active = set()

    async def refresh(self, *, force=False):
        async with self.lock:
            projects = tuple(self.settings.projects.items())
            if force or projects != self.scanned_projects or time.monotonic() - self.scanned > 4:
                self.entries = await asyncio.to_thread(scan, self.settings)
                self.scanned_projects = projects
                self.scanned = time.monotonic()
            return self.entries

    async def snapshot(self, grants, *, force=False):
        if "sessions" not in grants:
            return []
        entries = await self.refresh(force=force)
        return self.public_sessions(entries, grants)

    def public_sessions(self, entries, grants):
        return [s.public("resume" in grants, ref in self.active) for ref, s in entries.items()]


@router.get("/api/sessions")
async def sessions(request: Request, fresh: bool = False, client=Depends(requires("sessions"))):
    # Leave normal foreground polling cached. An explicit handoff must see new turns.
    catalog = request.app.state.catalog
    entries = await catalog.refresh(force=fresh)
    latest = authenticated(request)
    grants = set(client["grants"]).intersection(latest["grants"])
    if latest["id"] != client["id"] or "sessions" not in grants:
        raise HTTPException(403, "permission_denied")
    # Project registration can change while a scan is running or still cached.
    projects = {
        name: path for name, path in catalog.settings.projects.items() if current_project(path)
    }
    entries = {
        ref: s
        for ref, s in entries.items()
        if s.project in projects and s.cwd.is_relative_to(projects[s.project])
    }
    items = catalog.public_sessions(entries, grants)
    # Keep these optional display hints out of task routing and session version checks.
    activity = {
        ref: s.activity
        for ref, s in entries.items()
        if s.activity and not (ref in catalog.active and s.state != "busy")
    }
    return dict(
        sessions=items,
        activity=activity,
        tools=[
            dict(
                name=name,
                installed=bool(agent_command(name)),
                count=sum(s["tool"] == name for s in items),
            )
            for name in COMMANDS
        ],
    )
