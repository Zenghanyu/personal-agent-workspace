"""Double-click launcher for source checkouts. Keep dependencies local to this checkout."""

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import venv
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUNTIME = ROOT / ".workspace-venv"
REQUIREMENTS = (
    "desktop/requirements.txt",
    "device/requirements.txt",
    "device/windows-screen-requirements.txt",
)


def prepare():
    if sys.version_info[:2] != (3, 13) or sys.maxsize < 2**32:
        raise SystemExit("Workspace requires Python 3.13 (64-bit).")
    stamp = RUNTIME / ".workspace-runtime"
    python = RUNTIME / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
    fingerprint = hashlib.sha256(str((sys.version, sys.executable, ROOT)).encode())
    for name in REQUIREMENTS:
        fingerprint.update((ROOT / name).read_bytes())
    version = fingerprint.hexdigest()
    if RUNTIME.is_symlink() or RUNTIME.is_junction() or stamp.is_symlink():
        raise SystemExit("Workspace requires a local runtime directory.")
    if not RUNTIME.exists():
        RUNTIME.mkdir(mode=0o700)
        stamp.touch(exist_ok=False)
    if not stamp.is_file():
        raise SystemExit(
            "Workspace could not verify its runtime folder. Keep your files and use a fresh checkout."
        )
    if not python.exists() or stamp.read_text("ascii") != version:
        print("Preparing the Workspace desktop environment...", flush=True)
        venv.EnvBuilder(with_pip=True).create(RUNTIME)
        subprocess.run(
            [
                str(python),
                "-I",
                "-m",
                "pip",
                "--disable-pip-version-check",
                "install",
                "--only-binary=:all:",
                "--quiet",
                "-r",
                REQUIREMENTS[0],
            ],
            check=True,
            cwd=ROOT,
        )
        subprocess.run([str(python), "-I", "-m", "pip", "check"], check=True, cwd=ROOT)
        stamp.write_text(version, encoding="ascii")
    return python


def optional_mac_capture():
    if sys.platform != "darwin" or not shutil.which("xcode-select"):
        return
    helper = ROOT / "mac/.build/release/WorkspaceCapture"
    if helper.is_file():
        latest = max(
            path.stat().st_mtime for path in (ROOT / "mac/Sources/WorkspaceCapture").glob("*.swift")
        )
        if latest <= helper.stat().st_mtime:
            return
    if subprocess.run(["xcode-select", "-p"], capture_output=True).returncode:
        return
    print("Preparing the optional Mac screen viewer...", flush=True)
    build = subprocess.run(
        ["swift", "build", "--package-path", "mac", "-c", "release", "--product", "WorkspaceCapture"],
        cwd=ROOT,
    )
    if build.returncode:
        print("WorkspaceCapture build failed. Other features are still available.", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--check", action="store_true", help="Check the launcher offscreen, without starting a node"
    )
    args = parser.parse_args()
    os.umask(0o077)
    python = prepare()
    optional_mac_capture()
    command = [str(python), "-E", "-s", "-m", "desktop"]
    if args.check:
        command[-1] = "desktop.check"
    return subprocess.run(command, cwd=ROOT).returncode


if __name__ == "__main__":
    sys.exit(main())
