"""Disposable HTTPS node for file notices, saving images and offline previews on an isolated simulator."""

import argparse
import asyncio
import base64
import os
import secrets
from pathlib import Path

import uvicorn

from device.api import create_app
from device.config import Settings
from device.identity import Store


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, required=True)
    args = parser.parse_args()
    os.umask(0o077)
    settings = Settings.load(args.home)
    clients = Store(args.home).clients()
    if not (
        settings.name == "Workspace Files QA"
        and settings.address == "127.0.0.1"
        and not settings.via_host
        and len(clients) == 1
        and clients[0]["grants"] == ["files"]
        and settings.directory.resolve() == (args.home / "deliveries").resolve()
        and not settings.directory.is_symlink()
        and not any(settings.directory.iterdir())
    ):
        parser.error("Requires an empty file-only loopback test node and its simulator pairing")
    seed = settings.directory / "Workspace-Start.txt"
    output = settings.directory / ("Workspace-Preview-" + secrets.token_hex(4) + ".png")
    # Explicit test payload so clients see a distinct file version on every run.
    image = base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )
    with seed.open("xb") as f:
        f.write(b"Disposable Workspace file notice QA")
    app = create_app(args.home, settings)
    done = asyncio.Event()

    @app.middleware("http")
    async def observe(request, call_next):
        response = await call_next(request)
        if request.url.path.startswith("/api/files/") and response.status_code == 200:
            item = app.state.deliveries.items[request.url.path.split("/")[-1]]
            if item.name == seed.name and not output.exists():
                with output.open("xb") as f:
                    f.write(image)
                print("Published a new image after opening the first delivery", flush=True)
            if item.name == output.name:
                done.set()
        return response

    server = uvicorn.Server(
        uvicorn.Config(
            app,
            host="127.0.0.1",
            port=settings.port,
            ssl_keyfile=str(args.home / "identity.key"),
            ssl_certfile=str(args.home / "identity.pem"),
            log_level="warning",
            access_log=False,
            proxy_headers=False,
        )
    )
    task = asyncio.create_task(server.serve())
    try:
        print("Waiting for the seed download", flush=True)
        await asyncio.wait_for(done.wait(), timeout=145)
        print("Image delivered. Disconnecting the source for the restart test", flush=True)
        await asyncio.sleep(0.8)
    finally:
        server.should_exit = True
        await task
        if seed.is_file() and seed.read_bytes() == b"Disposable Workspace file notice QA":
            seed.unlink()
        if output.is_file() and output.read_bytes() == image:
            output.unlink()


if __name__ == "__main__":
    asyncio.run(main())
