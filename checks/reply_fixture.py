"""A standalone, local-only OpenClaw stream for the optional iOS reply UI test."""

import argparse
import json
import os
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import UUID

import uvicorn

from device.api import create_app
from device.config import Settings
from device.identity import Store

NAME = "Workspace Reply QA"


class Gateway(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if (
            self.path != "/v1/chat/completions"
            or request.get("stream") is not True
            or request["messages"][-1] != {"role": "user", "content": "Weekend"}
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
