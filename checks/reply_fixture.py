"""A standalone, local-only OpenClaw stream for the optional iOS reply UI test."""

import argparse
import json
import os
import socket
import subprocess
import threading
import time
from contextlib import contextmanager, nullcontext
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import UUID

import uvicorn

from device.api import create_app
from device.config import Settings
from device.identity import Store

NAME = "Workspace Reply QA"
EXPORT = """# 导出自查纪要

| 项目 | 结论 |
| --- | --- |
| 排版 | 正常 |
| 表格 | 正常 |

- 📌 缩进伪代码待复核

    若校验通过则导出
    否则记录问题并重试

This sentence is deliberately longer than the activity preview.
最后一行保留。"""


@contextmanager
def upload_target(root, cache):
    """An independent file-only recipient. No identity or upload grant on the chat node changes."""
    invite_path = cache / "WorkspaceReplyFilesQA.json"
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        node = Settings(
            name="Workspace Reply Files QA", port=listener.getsockname()[1], directory=root / "files"
        )
        node.initialize(root)
        app = create_app(root, node)
        # Issuing the invitation initializes the TLS identity before the HTTPS thread starts.
        invite = Store(root).invite(node, ["files", "upload"])
        server = uvicorn.Server(
            uvicorn.Config(
                app,
                host="127.0.0.1",
                port=node.port,
                ssl_keyfile=str(root / "identity.key"),
                ssl_certfile=str(root / "identity.pem"),
                proxy_headers=False,
                access_log=False,
            )
        )
        thread = threading.Thread(target=server.run, kwargs={"sockets": [listener]}, daemon=True)
        thread.start()
        try:
            with invite_path.open("x") as handle:
                json.dump(invite, handle)
            yield
        finally:
            server.should_exit = True
            thread.join(timeout=8)
            if invite_path.exists() and json.loads(invite_path.read_text()) == invite:
                invite_path.unlink()
        copies = list(node.directory.glob("Workspace-*.md"))
        if len(copies) != 1 or copies[0].read_bytes() != EXPORT.encode():
            raise RuntimeError("Expected exactly one complete, unmodified Markdown reply")
        print("Verified exported Markdown reply", copies[0].stat().st_size, flush=True)


class Gateway(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if (
            self.path != "/v1/chat/completions"
            or request.get("stream") is not True
            or request["messages"][-1] not in (
                {"role": "user", "content": "Weekend"},
                {"role": "user", "content": "Export"},
            )
        ):
            self.send_error(400)
            return
        print("Received one generation request", flush=True)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def send(event):
            self.wfile.write(("data: " + json.dumps(event) + "\n\n").encode())
            self.wfile.flush()

        # The stop-button check deliberately disconnects from a live stream.
        try:
            if request["messages"][-1]["content"] == "Export":
                send({"choices": [{"delta": {"reasoning_content": "private-stub-must-not-render"}}]})
                send({"choices": [{"delta": {"content": EXPORT}}]})
                self.wfile.write(b"data: [DONE]\n\n")
            else:
                self.stream_answer(send)
        except (BrokenPipeError, ConnectionResetError):
            print("Stopped receiving the fixture response", flush=True)

    def stream_answer(self, send):
        send({"choices": [{"delta": {"reasoning_content": "private-stub-must-not-render"}}]})
        for delay, fragment in [
            (0.1, "<out"),
            (0.1, "line>按步行距离安排路线，午后留出休息时间。</outline>"),
            (1.3, "上午沿海边散步，中午去老街吃饭。"),
            (4.8, "\n\n下午找一家安静的咖啡馆，傍晚再去看日落。"),
        ]:
            time.sleep(delay)
            send({"choices": [{"delta": {"content": fragment}}]})
        send({"choices": [], "usage": {"total_tokens": 248}})
        self.wfile.write(b"data: [DONE]\n\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--simulator", required=True, type=UUID)
    parser.add_argument("--port", type=int, default=19473)
    parser.add_argument("--export", action="store_true", help="Check a transfer to a file-only node")
    args = parser.parse_args()
    simulator = str(args.simulator).upper()
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "-j"]))
    if not any(
        item["udid"].upper() == simulator and item["name"] == NAME and item["state"] == "Booted"
        for group in devices["devices"].values()
        for item in group
    ):
        parser.error(f"Requires a dedicated, running {NAME} simulator")
    data = subprocess.check_output(
        ["xcrun", "simctl", "get_app_container", simulator, "app.personalagent.workspace", "data"],
        text=True,
    ).strip()
    path = Path(data) / "Library/Caches/WorkspaceReplyQA.json"
    os.umask(0o077)
    with TemporaryDirectory() as tmp, ThreadingHTTPServer(("127.0.0.1", 0), Gateway) as fake:
        root = Path(tmp)
        config = root / "fixture.json"
        config.write_text(
            json.dumps(
                {
                    "agents": {
                        "entries": {"paw": {"tools": {"profile": "minimal", "deny": ["gateway"]}}}
                    },
                    "gateway": {"auth": {"token": "local-fixture"}, "port": fake.server_port},
                }
            )
        )
        settings = Settings(
            name=NAME, role="host", port=args.port, directory=root / "files", gateway=config
        )
        settings.initialize(root)
        invite = Store(root).invite(settings, ["chat"])
        with path.open("x") as handle:
            json.dump(invite, handle)
        threading.Thread(target=fake.serve_forever, daemon=True).start()
        try:
            with upload_target(root / "recipient", path.parent) if args.export else nullcontext():
                uvicorn.run(
                    create_app(root, settings),
                    host="127.0.0.1",
                    port=settings.port,
                    ssl_keyfile=str(root / "identity.key"),
                    ssl_certfile=str(root / "identity.pem"),
                    proxy_headers=False,
                    access_log=False,
                )
        finally:
            fake.shutdown()
            if path.exists() and json.loads(path.read_text()) == invite:
                path.unlink()


if __name__ == "__main__":
    main()
