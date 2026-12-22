"""Translate structured agent requests into one-use phone decisions."""

import json
import re

from .hooks import claude_questions, permission
from .reviews import Choice, Prompt, Question, Reply


def options(raw):
    return [
        Choice(label=item["label"], description=item.get("description") or "")
        if isinstance(item, dict)
        else Choice(label=item)
        for item in (raw or [])
    ]


async def decide(ask, build, timeout=None):
    try:
        prompt = build()
        seconds = max(1, min(300, int(timeout / 1000) - 1)) if timeout else 300
        if timeout is not None and timeout < 2000:
            return Reply(action="deny")
        return await ask(prompt, timeout=seconds)
    except (KeyError, ValueError, TypeError, AttributeError, OverflowError, PermissionError):
        # Unrepresentable, sensitive and stale requests never become approvals.
        return Reply(action="deny")


async def codex_request(ask, method, params, item):
    if method == "item/tool/requestUserInput":

        def build():
            questions = []
            for q in params["questions"]:
                if q.get("isSecret"):
                    raise ValueError("secret")
                questions.append(
                    Question(
                        id=q["id"],
                        header=q.get("header") or "",
                        text=q["question"],
                        choices=options(q.get("options")),
                        allowText=bool(q.get("isOther") or not q.get("options")),
                    )
                )
            return Prompt(kind="question", title="需要你的回答", questions=questions)

        reply = await decide(ask, build, params.get("autoResolutionMs"))
        return {"answers": {key: {"answers": values} for key, values in reply.answers.items()}}
    if method == "item/permissions/requestApproval":
        # These grants last a whole turn, beyond the scope of the one-operation button.
        return {"permissions": {}, "scope": "turn"}
    if method not in ("item/commandExecution/requestApproval", "item/fileChange/requestApproval"):
        return None

    def operation():
        if method == "item/fileChange/requestApproval":
            changes = item.get("changes")
            if not changes:
                raise ValueError("missing_changes")
            return permission(
                "修改文件",
                dict(changes=changes, reason=params.get("reason"), grantRoot=params.get("grantRoot")),
            )
        command = params.get("command") or item.get("command")
        network = params.get("networkApprovalContext")
        if not command and not network:
            raise ValueError("missing_operation")
        display = {
            key: params[key]
            for key in ("reason", "cwd", "additionalPermissions", "networkApprovalContext")
            if params.get(key) is not None
        }
        if not display.get("cwd") and item.get("cwd"):
            display["cwd"] = item["cwd"]
        return permission("访问网络" if network else "执行命令", {"command": command, **display})

    choices = params.get("availableDecisions")
    if choices is not None and "accept" not in choices:
        return {"decision": "decline" if "decline" in choices else "cancel"}
    reply = await decide(ask, operation)
    return {"decision": "accept" if reply.action == "allow" else "decline"}


async def claude_request(ask, request):
    denied = {"behavior": "deny", "message": "Operation not approved by the paired user."}
    if request.get("subtype") != "can_use_tool":
        return denied
    name = request.get("tool_name")
    data = request.get("input")
    if not isinstance(data, dict) or name in ("ExitPlanMode", "EnterPlanMode"):
        return denied
    if name == "AskUserQuestion":
        reply = await decide(ask, lambda: claude_questions(data))
        if reply.action == "answer":
            values = {
                q["question"]: ", ".join(reply.answers[str(i)]) for i, q in enumerate(data["questions"])
            }
            return {"behavior": "allow", "updatedInput": {**data, "answers": values}}
    else:
        reply = await decide(ask, lambda: permission(name, data))
        if reply.action == "allow":
            return {"behavior": "allow", "updatedInput": data}
    return denied


async def omp_request(ask, event):
    method = event["method"]
    title = event.get("title")
    timeout = event.get("timeout")
    cancel = {"cancelled": True}
    if event.get("secret") or method not in ("select", "confirm", "ask", "input"):
        return cancel
    if method == "confirm":
        reply = await decide(
            ask, lambda: Prompt(kind="permission", title=title, detail=event["message"]), timeout
        )
        return {"confirmed": reply.action == "allow"}
    if method == "select" and isinstance(title, str) and title.startswith("Allow tool: "):
        labels = event.get("options", [])
        if "Approve" not in labels or "Deny" not in labels:
            return cancel
        header, _, detail = title.partition("\n")
        if re.search(r"…|truncated|omitted", detail, re.I):
            return {"value": "Deny"}
        reply = await decide(
            ask, lambda: Prompt(kind="permission", title=header, detail=detail), timeout
        )
        return {"value": "Approve" if reply.action == "allow" else "Deny"}

    def build():
        if method == "ask":
            items = [
                Question(
                    id=q["id"],
                    header=q.get("header", ""),
                    text=q["question"],
                    choices=options(q.get("options")),
                    multiple=q.get("multi", False),
                    allowText=True,
                )
                for q in event["questions"]
            ]
        else:
            labels = event.get("options", [])
            # The mobile approval flow must never authorize a future run implicitly.
            if any(
                re.search(r"\b(always|remember|session|permanent)\b|始终|总是|永久|本次会话", s, re.I)
                for s in labels
            ):
                raise ValueError("persistent_choice")
            items = [
                Question(id="value", text=title, choices=options(labels), allowText=method == "input")
            ]
        return Prompt(kind="question", title="需要你的回答", questions=items)

    reply = await decide(ask, build, timeout)
    if reply.action != "answer":
        return cancel
    if method == "ask":
        answers = []
        for q in build().questions:
            values = reply.answers[q.id]
            entry = {"id": q.id, "selectedOptions": []}
            if set(values) <= {c.label for c in q.choices}:
                entry["selectedOptions"] = values
            else:
                entry["customInput"] = values[0]
            answers.append(entry)
        return {"answers": answers}
    return {"value": reply.answers["value"][0]}


async def acp_request(ask, params, tool):
    ids = {
        item.get("kind"): item.get("optionId")
        for item in params.get("options", [])
        if isinstance(item, dict)
    }
    approve = False
    if ids.get("allow_once") and tool.get("rawInput"):

        def build():
            args = tool["rawInput"]
            if isinstance(args, str):
                args = json.loads(args)
            return permission(tool.get("title") or "运行工具", args)

        reply = await decide(ask, build)
        approve = reply.action == "allow"
    option = ids.get("allow_once" if approve else "reject_once")
    return {
        "outcome": {"outcome": "selected", "optionId": option} if option else {"outcome": "cancelled"}
    }
