"""Synthetic diagnostics, a private test log and a local-only chat result."""

import argparse
import json
import os
import time
from pathlib import Path
from unittest.mock import patch

import uvicorn

from device.api import create_app
from device.config import MonitorSettings, Settings, ensure_private
from device.identity import Store
from device.monitor import key


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, required=True)
    parser.add_argument("--invite", type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    home = args.home.absolute()
    cfg = Settings(
        role="host",
        name="Workspace Monitor QA",
        port=17470,
        directory=home / "deliveries",
        gateway=home / "no-gateway",
        monitor=MonitorSettings(
            sources={
                "Worker": {"kind": "service", "name": "qa-worker"},
                "Proxy": {"kind": "container", "name": "qa-proxy"},
                "Health": {"kind": "log", "name": "health.log"},
            }
        ),
    )
    if not home.exists():
        cfg.initialize(home)
        ensure_private(home / "monitor-logs")
        (home / "monitor-logs" / "health.log").write_text("internal sample\nToken: should be hidden\n")
    else:
        saved = Settings.load(home)
        if saved.model_copy(update={"id": cfg.id}) != cfg:
            parser.error("Use a dedicated Workspace Monitor QA fixture")
        cfg = saved
    if args.invite is not None:
        invite = Store(home).invite(cfg, ["monitor", "chat"])
        with args.invite.open("x") as file:
            json.dump(invite, file)
    cfg = cfg.model_copy(update={"chat_models": ["deepseek/deepseek-flash", "deepseek/deepseek-v4-pro"]})
    app = create_app(home, cfg)

    def sample():
        states = {"Worker": "failed", "Proxy": "running", "Health": "unknown"}
        return dict(
            timestamp=time.time(),
            total=2,
            cores=4,
            processes=[
                dict(pid=41, name="SampleOne", cpu=108.9, memory=9123400, state="running"),
                dict(pid=42, name="SampleTwo", cpu=12.3, memory=93940300, state="running"),
            ],
            sources=[
                dict(id=key(label, spec), label=label, kind=spec.kind, state=states[label])
                for label, spec in cfg.monitor.sources.items()
            ],
        )

    async def answer(settings, owner, thread, prompt, progress, activity, context):
        if prompt == "Check saved preferences":
            assert context.selected == "deepseek/deepseek-v4-pro"
            assert context.notes == "short replies"
            context.receive(
                dict(
                    prompt_tokens=87,
                    completion_tokens=13,
                    total_tokens=100,
                    prompt_tokens_details=dict(cached_tokens=33),
                )
            )
            print("Model and notes verified locally", flush=True)
            return "模型和偏好已核对。", 100
        if prompt == "Check cleared preferences":
            assert context.selected == "default" and not context.notes
            print("Cleared notes verified locally", flush=True)
            return "笔记已移除。", 4
        assert context.omit and not context.notes
        forbidden = (
            "SampleOne",
            "SampleTwo",
            "Worker",
            "Proxy",
            "Health",
            "Monitor QA",
            "internal sample",
            "should be hidden",
            "127.0.0.1",
            "qa-proxy",
            "qa-worker",
        )
        assert not any(value in prompt for value in forbidden)
        assert "异常 1 个" in prompt and "（4 核）" in prompt and "2 个进程" in prompt
        print("Numerical diagnostic summary verified", flush=True)
        return "摘要检查通过，仅收到数值和诊断请求。", 48

    app.state.monitor.snapshot = sample
    with patch("device.execution.chat", answer):
        uvicorn.run(
            app,
            host="127.0.0.1",
            port=cfg.port,
            access_log=False,
            proxy_headers=False,
            ssl_keyfile=str(home / "identity.key"),
            ssl_certfile=str(home / "identity.pem"),
        )


if __name__ == "__main__":
    main()
