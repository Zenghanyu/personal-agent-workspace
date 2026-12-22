"""Install or remove local consent hooks in one project selected by its owner."""

import argparse
import hashlib
import json
import os
import shlex
import sys
import tempfile
from pathlib import Path

from .config import Settings, ensure_private
from .identity import Store
from .reviews import Reviews

FILES = ("__init__", "access", "catalog", "config", "identity", "reviews", "hooks")
CODEX = ".codex/hooks.json"
CLAUDE = ".claude/settings.local.json"


def write_new(path, content):
    if path.parent.is_symlink():
        raise ValueError("Refusing a symlinked configuration directory")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with path.open("x", encoding="utf-8") as output:
        output.write(content)


def runtime(home, project, owner):
    """Freeze a small private copy so a later checkout cannot change a trusted hook."""
    root = home / "bridges"
    ensure_private(root)
    package = Path(__file__).parent
    modules = {name + ".py": (package / (name + ".py")).read_bytes() for name in FILES}
    driver = (
        "import sys\nfrom pathlib import Path\n"
        "sys.path.insert(0, str(Path(__file__).resolve().parent))\n"
        "from device.hooks import main\n"
        f"sys.argv.extend({['--home', str(home), '--client', owner, '--project=' + project, '--when-online', '--timeout', '90']!r})\n"
        "main()\n"
    )
    digest = hashlib.sha256(driver.encode() + b"".join(modules.values())).hexdigest()[:24]
    target = root / digest
    if target.exists():
        ensure_private(target)
        if (target / "run.py").read_text() != driver or any(
            (target / "device" / k).read_bytes() != v for k, v in modules.items()
        ):
            raise ValueError("Local bridge files changed")
        return target / "run.py"
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        source = Path(tmp) / "package"
        (source / "device").mkdir(mode=0o700, parents=True)
        for name, data in modules.items():
            (source / "device" / name).write_bytes(data)
        (source / "run.py").write_text(driver)
        source.rename(target)
    return target / "run.py"


def definitions(driver):
    def group(tool, matcher=None):
        command = shlex.join([os.path.abspath(sys.executable), "-I", str(driver), "--tool", tool])
        handler = dict(hooks=[dict(type="command", command=command, timeout=110)])
        if matcher:
            handler["matcher"] = matcher
        return [handler]

    return {
        CODEX: {"hooks": {"PermissionRequest": group("Codex CLI")}},
        CLAUDE: {
            "hooks": {
                "PermissionRequest": group("Claude Code"),
                "PreToolUse": group("Claude Code", "^AskUserQuestion$"),
            }
        },
    }


def manage(store, settings, project, owner, *, remove=False):
    if os.name != "posix":
        raise ValueError("Project hook installer requires a POSIX shell")
    folder = settings.projects.get(project)
    if not folder or not folder.is_dir() or folder.is_symlink() or not folder.is_absolute():
        raise ValueError("Choose an authorized project")
    folder = folder.resolve()
    home = store.home.resolve()
    if home.is_relative_to(folder):
        raise ValueError("Keep Workspace identity and hook runtime outside the project")
    records = home / "bridges"
    ensure_private(records)
    manifest = records / (hashlib.sha256(str(folder).encode()).hexdigest() + ".json")
    queue = Reviews(store, settings)
    if remove:
        info = json.loads(manifest.read_text())
        if info["owner"] != owner or info["project"] != project:
            raise ValueError("The installed hook belongs to another pairing")
        queue.unroute(owner, project)
        for name in (CODEX, CLAUDE):
            file = folder / name
            if (
                file.is_symlink()
                or file.parent.is_symlink()
                or (file.exists() and file.read_text() != info["content"][name])
            ):
                raise ValueError("Unlinked phone. A project file was edited, leaving both files intact")
        for name in (CODEX, CLAUDE):
            (folder / name).unlink(missing_ok=True)
        manifest.unlink()
        return

    if manifest.exists() or manifest.is_symlink():
        raise ValueError("This project already has a bridge")
    for name in (CODEX, CLAUDE):
        path = folder / name
        if path.exists() or path.is_symlink() or path.parent.is_symlink():
            raise ValueError("An existing project hook or local settings file must be preserved")
    driver = runtime(home, project, owner)
    content = {
        key: json.dumps(obj, indent=2, ensure_ascii=False) + "\n"
        for key, obj in definitions(driver).items()
    }
    queue.route(owner, project)
    written = []
    try:
        for name, payload in content.items():
            write_new(folder / name, payload)
            written.append(name)
        write_new(manifest, json.dumps(dict(project=project, owner=owner, content=content)))
    except BaseException:
        queue.unroute(owner, project)
        for name in written:
            path = folder / name
            if not path.is_symlink() and path.read_text() == content[name]:
                path.unlink()
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["install", "remove"])
    parser.add_argument("--home", type=Path, default=Path.home() / ".paw")
    parser.add_argument("--client", required=True)
    parser.add_argument("--project", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    home = args.home.expanduser().resolve()
    try:
        manage(
            Store(home), Settings.load(home), args.project, args.client, remove=args.action == "remove"
        )
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    if args.action == "install":
        print(
            "Project hooks created. Keep the project-local files out of version control. Review and trust the hook in the originating tool."
        )
    else:
        print("Project hooks disconnected and removed.")


if __name__ == "__main__":
    main()
