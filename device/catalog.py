"""Read-only discovery of local agent sessions. Never export message bodies."""

import argparse
import io
import itertools
import json
import os
import re
import shutil
import sqlite3
from contextlib import closing
from pathlib import Path

TOOLS = ("Codex App", "Codex CLI", "Claude Code", "OMP", "DeepSeek Harness")
ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
MAX_FRAMES = 12


def compressed(path, *, tail=False):
    """Bounded reads of DeepSeek's independent, append-only zstd frames."""
    window = 2 * 1024 * 1024
    with path.open("rb") as source:
        if tail:
            source.seek(max(0, os.fstat(source.fileno()).st_size - window))
        data = source.read(window)
    return compressed_events(data, tail=tail)


def compressed_events(data, *, tail):
    if tail:
        offset = len(data)
        for _ in range(MAX_FRAMES):
            previous = data.rfind(ZSTD_MAGIC, 0, offset)
            if previous < 0:
                break
            offset = previous
        if offset == len(data):
            return b""
        data = data[offset:]
    limit = 4 * 1024 * 1024 if tail else 128 * 1024
    output = decode_zstd(data, limit, complete=tail)
    if tail and (len(output) > limit or not output.endswith(b"\n")):
        return b""
    return output


def decode_zstd(data, limit, *, complete=False):
    try:
        try:
            from compression import zstd
        except ImportError:
            import zstandard as zstd

            decoder = zstd.ZstdDecompressor(max_window_size=1 << 24)
            with decoder.stream_reader(io.BytesIO(data), read_across_frames=True) as stream:
                output = stream.read(limit + 1)
            if complete and len(output) <= limit:
                # The streaming reader silently accepts an unfinished last frame.
                # Verify EOF only after bounding expansion across the same bytes.
                rest = data
                for _ in range(MAX_FRAMES):
                    if not rest:
                        break
                    frame = decoder.decompressobj()
                    frame.decompress(rest)
                    if not frame.eof:
                        return b""
                    rest = frame.unused_data
                if rest:
                    return b""
            return output
        else:
            output = bytearray()
            for _ in range(MAX_FRAMES):
                if not data or len(output) > limit:
                    break
                frame = zstd.ZstdDecompressor(options={zstd.DecompressionParameter.window_log_max: 24})
                output += frame.decompress(data, limit + 1 - len(output))
                if not frame.eof:
                    if complete:
                        return b""
                    break
                data = frame.unused_data
            if complete and data:
                return b""
    except (ImportError, EOFError):
        return b""
    except zstd.ZstdError:
        return b""
    return bytes(output)


def header(path):
    with io.BytesIO(compressed(path)) if path.suffix == ".zstd" else path.open("rb") as stream:
        for _ in range(16):
            line = stream.readline(128 * 1024)
            if not line or len(line) == 128 * 1024:
                break
            row = json.loads(line)
            if isinstance(row, dict):
                yield row


def describe(provider, path):
    return describe_rows(provider, path, header(path))


def describe_rows(provider, path, rows):
    if provider == "DeepSeek Harness":
        if not re.fullmatch(r"session(?:\.v[1-9]\d*)?\.jsonl(?:\.zstd)?", path.name):
            return None
        row = next(rows, {})
        if (
            row.get("type") == "session"
            and not row.get("parentSession")
            and not row.get("delegationDepth")
        ):
            return provider, row.get("id"), row.get("cwd")
        return None
    for row in rows:
        if provider == "Codex" and row.get("type") == "session_meta":
            meta = row.get("payload", {})
            if not isinstance(meta, dict) or isinstance(meta.get("source"), dict):
                return None
            origin = str(meta.get("originator", "")).lower()
            if "desktop" in origin:
                tool = "Codex App"
            elif meta.get("source") == "cli" or origin in ("codex_cli_rs", "codex_exec"):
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
                with closing(
                    sqlite3.connect(db.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.2)
                ) as conn:
                    conn.execute("PRAGMA trusted_schema=OFF")
                    fields = {row[1] for row in conn.execute("PRAGMA table_xinfo(sessions)")}
                    activity = "coalesce(created_at, 0)"
                    if "last_opened_at" in fields:
                        activity = f"max(coalesce(last_opened_at, 0), {activity})"
                    events = {row[1] for row in conn.execute("PRAGMA table_xinfo(events)")}
                    if "head_segment_id" in fields and {"segment_id", "time", "seq"} <= events:
                        # Compare the active segment with archival JSONL *before*
                        # deduplicating the two formats. Ignore sibling segments.
                        activity = f"""max({activity}, coalesce(
                            (SELECT e.time FROM events AS e WHERE e.segment_id=sessions.head_segment_id
                             ORDER BY e.seq DESC LIMIT 1), 0))"""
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
        paths = root.rglob("*.jsonl")
        if provider == harness:
            paths = itertools.chain(paths, root.rglob("session*.jsonl.zstd"))
        for path in paths:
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
