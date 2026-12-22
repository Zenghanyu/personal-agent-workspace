"""Loopback QA. Only generated JPEGs and exact Python stubs, no real screen or GUI."""

import argparse
import os
import subprocess
import sys
from pathlib import Path

import uvicorn

from device.api import create_app
from device.bark import provider_file
from device.config import Settings, ensure_private
from device.identity import Store, certificate
from device.skydive import GRANTS, identify
from device.test_skydive import BRIDGE, make_stub

CAPTURE = r"""
import sys,time
from pathlib import Path
if sys.argv[1:]==["list"]:
    print('{"permitted":true,"displays":[{"id":42,"width":480,"height":300,"primary":true}]}')
elif sys.argv[1:3]==["stream","42"]:
    data=Path(__file__).with_name("sample.jpg").read_bytes()
    while True:
        sys.stdout.buffer.write(len(data).to_bytes(4,"big")+data)
        sys.stdout.buffer.flush()
        time.sleep(.4)
"""
SAMPLE = r"""
import Foundation
import CoreImage
let ci=CIContext()
let image=CIImage(color: CIColor(red:0.14,green:0.25,blue:0.53))
    .cropped(to:CGRect(x:0,y:0,width:480,height:300))
let data=ci.jpegRepresentation(of:image,colorSpace:CGColorSpaceCreateDeviceRGB())!
FileHandle.standardOutput.write(data)
"""


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, required=True)
    args = parser.parse_args()
    os.umask(0o077)
    home = args.home.absolute().resolve()
    if sys.platform != "darwin" or home.name != "desktop-qa":
        parser.error("Use a dedicated Mac desktop-qa directory")
    new = not home.exists()
    screen = home / "SyntheticCapture"
    helper = home / "SyntheticGUI"
    if new:
        ensure_private(home)
        make_stub(home, screen.name, CAPTURE)
        make_stub(home, helper.name, BRIDGE)
        data = subprocess.check_output(["xcrun", "swift", "-"], input=SAMPLE.encode(), timeout=90)
        (home / "sample.jpg").write_bytes(data)
    for path, code in [(screen, CAPTURE), (helper, BRIDGE)]:
        if path.is_symlink() or path.read_text() != "#!" + sys.executable + "\n" + code:
            parser.error("Unexpected helper")
    settings = Settings(
        role="primary",
        name="Workspace Desktop QA",
        port=17473,
        capture=screen,
        skydive=identify(helper),
        directory=home / "files",
    )
    if new:
        settings.initialize(home)
    else:
        disk = Settings.load(home)
        if disk.model_copy(update={"id": settings.id}) != settings:
            parser.error("Requires isolated fixture settings")
        settings = disk
    if provider_file(home).exists() or any(set(c["grants"]) != GRANTS for c in Store(home).clients()):
        parser.error("Unexpected fixture permissions")
    certificate(home, settings)
    uvicorn.run(
        create_app(home, settings),
        host="127.0.0.1",
        port=settings.port,
        proxy_headers=False,
        ssl_keyfile=str(home / "identity.key"),
        ssl_certfile=str(home / "identity.pem"),
        access_log=False,
        log_level="warning",
    )


if __name__ == "__main__":
    main()
