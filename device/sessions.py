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
from dataclasses import dataclass
from pathlib import Path

from fastapi import APIRouter, Depends, Request

from . import catalog
from .access import requires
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


def latest_state(tool, rows):
    """Require an explicit end event. A long silence is not a sign of completion."""
    for row in rows:
        kind = row.get("type")
        if tool.startswith("Codex"):
            payload = row.get("payload")
            if not isinstance(payload, dict):
                continue
            event = payload.get("type")
            if kind == "event_msg" and event in ("task_complete", "turn_aborted"):
                return "idle"
            if kind == "event_msg" and event in ("task_started", "user_message", "agent_message"):
                return "busy"
            if kind == "response_item" and event in ("function_call", "custom_tool_call", "message"):
                return "busy"
        elif tool == "DeepSeek Harness":
            if kind == "turn/end":
                return "idle"
            if kind in ("turn/start", "step/start", "user/message", "assistant/message"):
                return "busy"
        elif tool == "Claude Code":
            if kind == "user":
                return "busy"
            if kind == "assistant" and isinstance(row.get("message"), dict):
                return (
                    "idle"
                    if row["message"].get("stop_reason") in ("end_turn", "stop_sequence")
                    else "busy"
                )
        elif tool == "OMP" and kind == "message" and isinstance(row.get("message"), dict):
            message = row["message"]
            if message.get("role") == "assistant" and message.get("stopReason") in (
                "stop",
                "error",
                "aborted",
            ):
                return "idle"
            return "busy"
    return "unknown"


def deepseek_activity(path, identifier):
    # The latest turn must be on this session's own segment, not a sibling or parent.
    with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0.2)) as db:
        rows = db.execute(
            """SELECT e.type,e.time FROM sessions AS s JOIN events AS e
               ON e.segment_id=s.head_segment_id WHERE s.session_id=? ORDER BY e.seq DESC LIMIT 128""",
            (identifier,),
        ).fetchall()
    return latest_state("DeepSeek Harness", (dict(type=r[0]) for r in rows)), rows[0][
        1
    ] / 1000 if rows else 0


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
                state, event_time = deepseek_activity(path.absolute(), identifier)
                updated = max(updated, event_time)
            else:
                state = latest_state(tool, tail(path))
        except (OSError, ValueError, RuntimeError, TypeError, sqlite3.Error):
            continue
        if time.time() - updated < 3:
            state = "busy"
        if tool not in commands:
            commands[tool] = agent_command(tool)
        executable = commands[tool]
        if tool in ("Codex App", "Codex CLI", "Claude Code") and not UUID_ID.fullmatch(identifier):
            executable = None
        ref = hashlib.sha256(f"{settings.id}:{tool}:{identifier}".encode()).hexdigest()[:32]
        sessions[ref] = Session(ref, tool, project, updated, state, identifier, cwd, path, executable)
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
        return [s.public("resume" in grants, ref in self.active) for ref, s in entries.items()]


@router.get("/api/sessions")
async def sessions(request: Request, fresh: bool = False, client=Depends(requires("sessions"))):
    # Leave normal foreground polling cached. An explicit handoff must see new turns.
    items = await request.app.state.catalog.snapshot(client["grants"], force=fresh)
    return dict(
        sessions=items,
        tools=[
            dict(
                name=name,
                installed=bool(agent_command(name)),
                count=sum(s["tool"] == name for s in items),
            )
            for name in COMMANDS
        ],
    )
