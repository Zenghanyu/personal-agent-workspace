"""Entry point for the packaged desktop and its fixed, isolated helpers."""

import os
import runpy
import sys
from pathlib import Path


def worker(args, root, platform):
    # Existing node code starts these helpers with sys.executable. There is no
    # general-purpose script or "-c" interpreter in this application.
    folder = root / "device"
    if platform == "darwin" and args[:1] == [str(folder / "pty_attach.py")]:
        return "device.pty_attach", args
    if platform == "win32" and args[:1] == ["-I"]:
        for module in ("windows_pty", "windows_screen"):
            if args[1:2] == [str(folder / (module + ".py"))]:
                return "device." + module, args[1:]
    return None


def main():
    os.umask(0o077)
    args = sys.argv[1:]
    if getattr(sys, "frozen", False):
        selected = worker(args, Path(sys._MEIPASS).resolve(), sys.platform)
        if selected:
            module, sys.argv = selected
            runpy.run_module(module, run_name="__main__")
            return 0
    if sys.platform == "darwin":
        # Finder normally supplies only the system PATH. Test launches deliberately
        # have no access to Homebrew commands so missing components fail the build.
        search = (
            []
            if args in (["--check"], ["--check-terminal"])
            else ["/opt/homebrew/bin", "/usr/local/bin"]
        )
        if getattr(sys, "frozen", False):
            search.insert(0, str(Path(sys._MEIPASS) / "workspace-bin"))
        os.environ["PATH"] = os.pathsep.join([*search, os.environ.get("PATH", os.defpath)])
        args = [arg for arg in args if not arg.startswith("-psn_")]
    if args in (["--check"], ["--check-terminal"]):
        from desktop.bundle_check import verify

        verify(terminal=args == ["--check-terminal"])
        return 0
    locate = ""
    if (
        sys.platform == "darwin" and len(args) == 2 and args[0] == "--locate"
        and args[1].startswith("/") and not args[1].startswith("//")
        and ".." not in Path(args[1]).parts and args[1].isprintable()
    ):
        # A location hint for the system picker, never permission to connect.
        locate = args[1]
    elif args:
        return 2
    from desktop.__main__ import main as desktop_main

    return desktop_main(locate=locate)


if __name__ == "__main__":
    sys.exit(main())
