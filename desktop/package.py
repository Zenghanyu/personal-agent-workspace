"""Build an offline preview, then unpack and test the deliverable outside the checkout."""

import argparse
import hashlib
import os
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import sysconfig
import tempfile
import zipfile
from importlib import metadata
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ICON = Path("ios/Workspace/Assets.xcassets/AppIcon.appiconset/AppIcon-Dark-1024.png")
MAC = sys.platform == "darwin"
DESKTOP_VERSION = "0.1.0"
DESKTOP_BUILD = "14"


def minimum_version(commands):
    """Only read deployment targets, never an SDK or linker version."""
    modern = re.findall(r"(?m)^\s*minos\s+(\d+(?:\.\d+){1,2})\s*$", commands)
    legacy = re.findall(
        r"cmd LC_VERSION_MIN_MACOSX\s+cmdsize \d+\s+version (\d+(?:\.\d+){1,2})", commands
    )
    if not modern and not legacy:
        raise RuntimeError("Missing macOS deployment target")
    return max(tuple(map(int, item.split("."))) for item in modern + legacy)


def mac_metadata(bundle):
    # Include the embedded runtime, Qt plugins and tmux, not only the launcher.
    binaries = []
    for path in bundle.rglob("*"):
        if path.is_symlink():
            if not path.resolve(strict=True).is_relative_to(bundle):
                raise RuntimeError("Desktop app contains an external symbolic link")
            continue
        if path.is_file():
            with path.open("rb") as stream:
                if stream.read(4).hex() in {"cffaedfe", "feedfacf", "cafebabe", "cafebabf"}:
                    binaries.append(path)
    if bundle / "Contents/MacOS/Workspace" not in binaries:
        raise RuntimeError("Missing desktop executable")
    versions = []
    for path in binaries:
        commands = subprocess.check_output(
            ["vtool", "-arch", platform.machine(), "-show-build", path], text=True
        )
        versions.append(minimum_version(commands))
    for offset in range(0, len(binaries), 60):
        refs = subprocess.check_output(["otool", "-L", *binaries[offset : offset + 60]], text=True)
        for line in refs.splitlines():
            if line.startswith("\t/") and not line.startswith(("\t/usr/lib/", "\t/System/Library/")):
                raise RuntimeError("Unbundled library dependency: " + line.strip())
    return {
        "CFBundleShortVersionString": DESKTOP_VERSION,
        "CFBundleVersion": DESKTOP_BUILD,
        "LSMinimumSystemVersion": ".".join(map(str, max(versions))),
    }


def configure_mac(bundle):
    path = bundle / "Contents/Info.plist"
    info = plistlib.loads(path.read_bytes())
    values = mac_metadata(bundle)
    info.update(values)
    path.write_bytes(plistlib.dumps(info, sort_keys=False))
    subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", bundle], check=True)
    print(f"Workspace {DESKTOP_VERSION} ({DESKTOP_BUILD}), macOS >= {values['LSMinimumSystemVersion']}")
    return values


def notices(folder):
    shutil.copytree(ROOT / "desktop/licenses", folder)
    index = [
        "Workspace desktop development preview",
        "https://github.com/Zenghanyu/personal-agent-workspace",
        "",
    ]
    for dist in sorted(metadata.distributions(), key=lambda item: item.name.lower()):
        name = dist.name
        if name in {"pip", "pyinstaller-hooks-contrib", "macholib", "altgraph", "setuptools"}:
            continue
        index.append(f"{name} {dist.version}")
        for entry in dist.files or ():
            if not any(part.endswith(".dist-info") for part in entry.parts):
                continue
            if not entry.name.upper().startswith(("LICENSE", "NOTICE", "COPYING")):
                continue
            dest = folder / name / entry.name
            dest.parent.mkdir(exist_ok=True)
            shutil.copyfile(entry.locate(), dest)
    for base in (Path(sysconfig.get_path("stdlib")), Path(sys.base_prefix)):
        if (base / "LICENSE.txt").exists():
            shutil.copyfile(base / "LICENSE.txt", folder / "Python-LICENSE.txt")
            break
    index.extend(
        [
            "",
            "Qt for Python and Shiboken",
            "https://code.qt.io/cgit/pyside/pyside-setup.git/",
            "https://www.qt.io/licensing/open-source-lgpl-obligations",
            "https://www.gnu.org/licenses/lgpl-3.0.txt",
            "https://www.gnu.org/licenses/gpl-3.0.txt",
        ]
    )
    (folder / "Components.txt").write_text("\n".join(index) + "\n", encoding="utf-8")


def mac_helpers(work, data):
    swift = [
        "swift",
        "build",
        "--package-path",
        str(ROOT / "mac"),
        "--scratch-path",
        str(work / "swift"),
        "-c",
        "release",
        "-debug-info-format",
        "none",
        "--product",
        "WorkspaceCapture",
    ]
    subprocess.run(
        [
            *swift,
            "-Xswiftc",
            "-file-prefix-map",
            "-Xswiftc",
            f"{ROOT}=.",
        ],
        check=True,
    )
    helper = (
        Path(subprocess.check_output([*swift, "--show-bin-path"], text=True).strip())
        / "WorkspaceCapture"
    )
    brew = Path(subprocess.check_output(["brew", "--prefix"], text=True).strip()) / "opt"
    tmux = brew / "tmux/bin/tmux"
    if not tmux.is_file():
        raise RuntimeError("Install tmux on the build Mac first")
    for name in ("tmux", "ncurses", "utf8proc", "libevent", "jemalloc"):
        for filename in ("COPYING", "LICENSE", "LICENSE.md"):
            path = brew / name / filename
            if path.is_file():
                shutil.copyfile(path, data / f"{name}-{filename}")
                break
    return helper, tmux


def freeze(work):
    data = work / "Notices"
    notices(data)
    command = [
        sys.executable,
        "-m",
        "PyInstaller",
        "--onedir",
        "--noupx",
        "--name",
        "Workspace",
        "--workpath",
        str(work / "build"),
        "--distpath",
        str(work / "dist"),
        "--specpath",
        str(work),
        "--paths",
        str(ROOT),
        "--icon",
        str(ROOT / ICON),
        "--log-level",
        "WARN",
        "--add-data",
        f"{ROOT / ICON}:{ICON.parent.as_posix()}",
        "--add-data",
        f"{data}:Notices",
        "--collect-submodules",
        "uvicorn",
        "--collect-submodules",
        "websockets",
    ]
    for script in ("planner.rb", "coordination.rb"):
        command += ["--add-data", f"{ROOT / 'core' / script}:core"]
    if MAC:
        helper, tmux = mac_helpers(work, data)
        command += [
            "--windowed",
            "--osx-bundle-identifier",
            "app.personalagent.workspace.desktop",
            "--hidden-import",
            "device.pty_attach",
            "--add-binary",
            f"{helper}:mac/.build/release",
            "--add-binary",
            f"{tmux}:workspace-bin",
        ]
    else:
        # The wheel ships a matched console host alongside conpty.dll.
        # PyInstaller's --collect-binaries only picks up the libraries.
        console_host = metadata.distribution("pywinpty").locate_file("winpty/OpenConsole.exe")
        if not console_host.is_file():
            raise RuntimeError("Missing pywinpty console host")
        # Console-enabled bootloader keeps the pipes for native worker processes.
        command += [
            "--console",
            "--hide-console",
            "hide-early",
            # PyWin32 loads this from native code when converting NTFS timestamps.
            "--hidden-import",
            "win32timezone",
            "--hidden-import",
            "device.windows_screen",
            "--hidden-import",
            "device.windows_pty",
            "--collect-binaries",
            "winpty",
            "--add-binary",
            f"{console_host}:winpty",
        ]
        for name in ("windows_terminal", "windows_files", "windows_pty", "windows_screen"):
            # Retain the fixed worker locations used for capability and identity checks.
            command += ["--add-data", f"{ROOT / 'device' / (name + '.py')}:device"]
    subprocess.run([*command, str(ROOT / "desktop/bundled.py")], cwd=ROOT, check=True)
    return work / "dist" / ("Workspace.app" if MAC else "Workspace")


def verify(archive, work, terminal, expected=None):
    # Build only from the explicit resource list. Reject private node state
    # even if a future dependency hook picks up an unexpected file.
    with zipfile.ZipFile(archive) as source:
        for entry in source.infolist():
            path = Path(entry.filename.lower())
            if (
                path.name in {".env", "identity.pem", "workspace.sqlite", "config.json"}
                or path.suffix in {".key", ".mobileprovision", ".sqlite", ".p12", ".p8"}
                or {".paw", ".git", "secrets"}.intersection(path.parts)
            ):
                raise RuntimeError("Unexpected private file in desktop package")
    test = work / "Offline QA"
    test.mkdir()
    if MAC:
        subprocess.run(["ditto", "-x", "-k", str(archive), str(test)], check=True)
        bundle = test / "Workspace.app"
        subprocess.run(["codesign", "--verify", "--strict", "--deep", str(bundle)], check=True)
        info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
        if not expected or not expected.items() <= info.items():
            raise RuntimeError("Incorrect desktop package version or deployment target")
        binary = bundle / "Contents/MacOS/Workspace"
    else:
        with zipfile.ZipFile(archive) as source:
            source.extractall(test)
        binary = test / "Workspace/Workspace.exe"
        helpers = binary.parent / "_internal/winpty"
        if not all((helpers / name).is_file() for name in ("conpty.dll", "OpenConsole.exe")):
            raise RuntimeError("Incomplete ConPTY package")
    # Reproduce a Finder / Explorer launch with no venv or project on PATH.
    env = {
        key: value
        for key, value in os.environ.items()
        if not key.upper().startswith(("PYTHON", "PIP_", "QT_", "DYLD_"))
    }
    env.pop("VIRTUAL_ENV", None)
    if MAC:
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    else:
        system = os.environ["SYSTEMROOT"]
        system32 = Path(system) / "System32"
        env["PATH"] = os.pathsep.join(
            [str(system32), system, str(system32 / "Wbem"), str(system32 / "WindowsPowerShell/v1.0")]
        )
    subprocess.run(
        [str(binary), "--check-terminal" if terminal else "--check"],
        env=env,
        cwd=test,
        timeout=100,
        check=True,
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, default=ROOT / ".build/desktop")
    parser.add_argument(
        "--terminal", action="store_true", help="Also verify one temporary local terminal"
    )
    args = parser.parse_args()
    if sys.platform not in {"darwin", "win32"} or sys.version_info[:2] != (3, 13):
        parser.error("Use a native Mac or Windows build environment with Python 3.13")
    os.umask(0o077)
    target = args.output.resolve()
    target.mkdir(parents=True, exist_ok=True)
    system = "macOS" if MAC else "Windows"
    name = f"Workspace-{system}-{platform.machine().lower()}.zip"
    if (target / name).exists():
        parser.error("Choose a new --output directory. A package with this name exists.")
    with tempfile.TemporaryDirectory(prefix="workspace-build-") as scratch:
        work = Path(scratch).resolve()
        app = freeze(work)
        archive = work / name
        expected = None
        if MAC:
            expected = configure_mac(app)
            subprocess.run(["ditto", "-c", "-k", "--keepParent", str(app), str(archive)], check=True)
        else:
            shutil.make_archive(str(archive.with_suffix("")), "zip", app.parent, app.name)
        verify(archive, work, args.terminal, expected)
        with archive.open("rb") as source, (target / name).open("xb") as output:
            shutil.copyfileobj(source, output)
        with (target / name).open("rb") as package:
            print(name, hashlib.file_digest(package, "sha256").hexdigest())


if __name__ == "__main__":
    main()
