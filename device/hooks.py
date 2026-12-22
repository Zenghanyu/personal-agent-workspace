"""Optional local Codex / Claude Code hook. Never installs or modifies agent settings."""

import argparse
import asyncio
import hashlib
import json
import os
import sqlite3
import sys
from pathlib import Path

from . import catalog
from .config import Settings
from .identity import Store
from .reviews import Choice, Prompt, Question, Reviews

MAX_EVENT = 128 * 1024
TOOLS = ("Codex App", "Codex CLI", "Claude Code")


def authorized_project(settings, cwd):
    if not isinstance(cwd, str) or not Path(cwd).is_absolute():
        return None
    directory = Path(cwd).resolve(strict=True)
    if not directory.is_dir():
        return None
    allowed = [
        (len(root.resolve().parts), name)
        for name, root in settings.projects.items()
        if root.is_dir() and not root.is_symlink() and directory.is_relative_to(root.resolve())
    ]
    return max(allowed)[1] if allowed else None


def claude_questions(params):
    items = []
    labels = set()
    for i, q in enumerate(params["questions"]):
        if q.get("isSecret") or q.get("question") in labels:
            raise ValueError("local_decision_required")
        labels.add(q["question"])
        choices = [
            Choice(label=opt["label"], description=opt.get("description", ""))
            for opt in q.get("options", [])
        ]
        if q.get("multiSelect") and any("," in opt.label for opt in choices):
            raise ValueError("ambiguous_label")
        items.append(
            Question(
                id=str(i),
                text=q["question"],
                header=q.get("header", ""),
                choices=choices,
                allowText=True,
                multiple=q.get("multiSelect", False),
            )
        )
    return Prompt(kind="question", title="需要你的回答", questions=items)


def permission(action, arguments):
    if not isinstance(arguments, dict) or not arguments:
        raise ValueError("missing_operation")
    if set(arguments) <= {"command", "description"} and isinstance(arguments.get("command"), str):
        text = arguments["command"]
        if arguments.get("description"):
            text += "\n\n" + arguments["description"]
    else:
        text = json.dumps(arguments, ensure_ascii=False, indent=2)
    return Prompt(kind="permission", title=action, detail=text)


def response(event, prompt, answer, params):
    if event == "PermissionRequest":
        return {
            "hookSpecificOutput": {
                "hookEventName": event,
                "decision": {"behavior": "allow" if answer.action == "allow" else "deny"},
            }
        }
    decision = dict(hookEventName="PreToolUse", permissionDecision="deny")
    if answer.action == "answer":
        values = {q.text: ", ".join(answer.answers[q.id]) for q in prompt.questions}
        decision.update(permissionDecision="allow", updatedInput={**params, "answers": values})
    return {"hookSpecificOutput": decision}


def codex_source(data):
    transcript = data.get("transcript_path")
    if isinstance(transcript, str):
        path = Path(transcript)
        try:
            if (
                path.is_absolute()
                and path.suffix == ".jsonl"
                and not path.is_symlink()
                and path.is_file()
                and path.resolve().is_relative_to(catalog.roots()["Codex"].resolve())
            ):
                record = catalog.describe("Codex", path)
                if record and data.get("session_id") == record[1]:
                    return record[0]
        except (ValueError, OSError, RuntimeError):
            pass
    return "Codex CLI"


async def handle(store, settings, owner, tool, data, timeout=300, *, only_project=None, online=False):
    if tool not in TOOLS or not isinstance(data, dict):
        return {}
    event = data.get("hook_event_name")
    action = data.get("tool_name")
    params = data.get("tool_input")
    question = event == "PreToolUse" and tool == "Claude Code" and action == "AskUserQuestion"
    if not question and (event != "PermissionRequest" or action in ("AskUserQuestion", "ExitPlanMode")):
        return {}
    if not isinstance(action, str) or not isinstance(params, dict):
        return {}
    project = authorized_project(settings, data.get("cwd"))
    if not project or (only_project is not None and project != only_project):
        return {}
    queue = Reviews(store, settings)
    if online and not queue.present(owner):
        return {}
    if tool == "Codex CLI":
        tool = codex_source(data)
    identifier = data.get("session_id")
    if not isinstance(identifier, str) or not identifier:
        return {}
    ref = hashlib.sha256(f"{settings.id}:{tool}:{identifier}".encode()).hexdigest()[:32]
    prompt = claude_questions(params) if question else permission(action, params)
    reply = await queue.ask(owner, project, tool, prompt, ref=ref, timeout=timeout, online=online)
    if reply is None:
        return {}
    return response(event, prompt, reply, params)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description="Local agent event to a trusted Workspace phone.")
    parser.add_argument("--home", type=Path, default=Path.home() / ".paw")
    parser.add_argument("--client", required=True)
    parser.add_argument("--project")
    parser.add_argument("--when-online", action="store_true")
    parser.add_argument("--tool", choices=TOOLS, required=True)
    parser.add_argument("--timeout", type=int, default=300, choices=range(5, 601), metavar="SECONDS")
    args = parser.parse_args()
    result = {}
    try:
        data = sys.stdin.buffer.read(MAX_EVENT + 1)
        if len(data) <= MAX_EVENT and os.environ.get("PAW_MANAGED_SESSION") != "1":
            settings = Settings.load(args.home)
            result = asyncio.run(
                handle(
                    Store(args.home),
                    settings,
                    args.client,
                    args.tool,
                    json.loads(data),
                    args.timeout,
                    only_project=args.project,
                    online=args.when_online,
                )
            )
    except (
        KeyError,
        ValueError,
        TypeError,
        AttributeError,
        RuntimeError,
        RecursionError,
        OSError,
        sqlite3.Error,
    ):
        # No decision for unrelated or unsupported events. Preserve the local approval path.
        pass
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
