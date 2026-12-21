"""Read-only discovery of local agent sessions. Never export message bodies."""

import argparse
import json
import os
import re
import shutil
import sqlite3
from contextlib import closing
from pathlib import Path

TOOLS = ("Codex App", "Codex CLI", "Claude Code", "OMP", "DeepSeek Harness")


def header(path):
    with path.open("rb") as stream:
        for _ in range(16):
            line = stream.readline(128 * 1024)
            if not line or len(line) == 128 * 1024:
                break
            row = json.loads(line)
            if isinstance(row, dict):
                yield row


def describe(provider, path):
    if provider == "DeepSeek Harness":
        if not re.fullmatch(r"session(?:\.v[1-9]\d*)?\.jsonl", path.name):
            return None
        row = next(header(path), {})
        if row.get("type") == "session" and not row.get("parentSession"):
            return provider, row.get("id"), row.get("cwd")
        return None
    for row in header(path):
        if provider == "Codex" and row.get("type") == "session_meta":
            meta = row.get("payload", {})
            if not isinstance(meta, dict) or isinstance(meta.get("source"), dict):
                return None
            origin = str(meta.get("originator", "")).lower()
            if "desktop" in origin:
                tool = "Codex App"
            elif meta.get("source") == "cli" or origin == "codex_cli_rs":
                tool = "Codex CLI"
            else:
                return None
            return tool, meta.get("id") or meta.get("session_id"), meta.get("cwd")
        if provider == "OMP" and row.get("type") == "session" and not row.get("parentSession"):
            return provider, row.get("id"), row.get("cwd")
        if provider == "Claude Code" and row.get("sessionId") and row.get("cwd"):
            if row.get("isSidechain"):
                return None
            return provider, row["sessionId"], row["cwd"]
    return None


def records(roots):
    sessions = {}
    harness = "DeepSeek Harness"
    if harness in roots:
        for db in roots[harness].rglob(".segments/sessions.sqlite"):
            if db.is_symlink() or not db.resolve().is_relative_to(roots[harness].resolve()):
                continue
            try:
                with closing(sqlite3.connect(db.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.2)) as conn:
                    fields = {row[1] for row in conn.execute("PRAGMA table_xinfo(sessions)")}
                    activity = (
                        "max(last_opened_at, created_at)" if "last_opened_at" in fields else "created_at"
                    )
                    rows = conn.execute(f"""SELECT session_id, cwd, {activity}
                                            FROM sessions WHERE parent_session IS NULL""")
                    for identifier, cwd, timestamp in rows:
                        if isinstance(identifier, str) and isinstance(timestamp, (float, int)):
                            sessions[harness, identifier] = dict(
                                tool=harness, id=identifier, updated=timestamp / 1000, cwd=cwd, path=db
                            )
            except sqlite3.Error:
                continue
    for provider, root in roots.items():
        for path in root.rglob("*.jsonl"):
            if "subagents" in path.parts or path.is_symlink():
                continue
            try:
                if not path.is_file() or not path.resolve().is_relative_to(root.resolve()):
                    continue
                record = describe(provider, path)
                if not record:
                    continue
                tool, identifier, cwd = record
                if not isinstance(identifier, str) or not identifier:
                    continue
                updated = path.stat().st_mtime
            except (OSError, ValueError, RecursionError):
                continue
            key = (tool, identifier)
            if key not in sessions or sessions[key]["updated"] < updated:
                sessions[key] = dict(tool=tool, id=identifier, updated=updated, cwd=cwd, path=path)
    return sorted(sessions.values(), key=lambda item: item["updated"], reverse=True)


def discover(roots):
    return [
        dict(
            tool=record["tool"],
            id=record["id"],
            updated=record["updated"],
            project=Path(record["cwd"]).name if isinstance(record["cwd"], str) else None,
        )
        for record in records(roots)
    ]


def roots():
    home = Path.home()
    return {
        "Codex": Path(os.getenv("CODEX_HOME", home / ".codex")) / "sessions",
        "Claude Code": Path(os.getenv("CLAUDE_CONFIG_DIR", home / ".claude")) / "projects",
        "OMP": Path(os.getenv("PI_CODING_AGENT_DIR", home / ".omp/agent")) / "sessions",
        "DeepSeek Harness": Path(os.getenv("DSH_HOME", home / ".dsh")),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--sessions", action="store_true", help="Include local IDs and project names")
    args = parser.parse_args()
    sessions = discover(roots())
    installed = {
        "Codex App": any(
            Path("/Applications", name).is_dir() for name in ("Codex.app", "Codex Beta.app")
        )
    }
    for tool, command in zip(TOOLS[1:], ("codex", "claude", "omp", "dsh")):
        installed[tool] = bool(shutil.which(command))
    report = {
        "tools": [
            {
                "name": tool,
                "detected": installed[tool],
                "count": sum(s["tool"] == tool for s in sessions),
            }
            for tool in TOOLS
        ]
    }
    if args.sessions:
        report["sessions"] = sessions
    print(json.dumps(report, ensure_ascii=False))


if __name__ == "__main__":
    main()
