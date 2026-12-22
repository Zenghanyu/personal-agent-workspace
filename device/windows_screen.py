"""Local, single-display Windows viewer. Runs in an isolated child with no input controls."""

import ctypes
import hashlib
import importlib.util
import io
import json
import os
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path

WORKER = Path(__file__).resolve()
PROFILES = {"economy": (768, 45, 2), "balanced": (1280, 65, 4), "detail": (1920, 78, 6)}


def supported():
    return (
        sys.platform == "win32"
        and WORKER.is_file()
        and all(importlib.util.find_spec(name) is not None for name in ("win32api", "win32ts", "PIL"))
    )


@dataclass(frozen=True)
class Monitor:
    name: str
    rect: tuple
    primary: bool

    @property
    def identifier(self):
        # The same numeric choice must not silently switch screens after a layout change.
        key = repr((self.name, self.rect, self.primary)).encode()
        return int.from_bytes(hashlib.sha256(key).digest()[:4], "big") or 1

    def public(self):
        left, top, right, bottom = self.rect
        return dict(id=self.identifier, width=right - left, height=bottom - top, primary=self.primary)


def active():
    from ctypes import wintypes as w

    import win32ts

    session = win32ts.ProcessIdToSessionId(os.getpid())
    if (
        not session
        or win32ts.WTSQuerySessionInformation(
            win32ts.WTS_CURRENT_SERVER_HANDLE, session, win32ts.WTSConnectState
        )
        != win32ts.WTSActive
    ):
        return False
    api = ctypes.WinDLL("user32", use_last_error=True)
    api.OpenInputDesktop.argtypes = [w.DWORD, w.BOOL, w.DWORD]
    api.OpenInputDesktop.restype = w.HANDLE
    api.GetUserObjectInformationW.argtypes = [
        w.HANDLE,
        ctypes.c_int,
        w.LPVOID,
        w.DWORD,
        ctypes.POINTER(w.DWORD),
    ]
    api.CloseDesktop.argtypes = [w.HANDLE]
    desktop = api.OpenInputDesktop(0, False, 1)
    if not desktop:
        return False
    try:
        name = ctypes.create_unicode_buffer(128)
        length = w.DWORD()
        ok = api.GetUserObjectInformationW(desktop, 2, name, ctypes.sizeof(name), ctypes.byref(length))
        return bool(ok and name.value.casefold() == "default")
    finally:
        api.CloseDesktop(desktop)


def monitors():
    import win32api

    if not active():
        return []
    results = []
    for handle, _, _ in win32api.EnumDisplayMonitors():
        info = win32api.GetMonitorInfo(handle)
        results.append(Monitor(info["Device"], tuple(info["Monitor"]), bool(info["Flags"] & 1)))
    if len(results) > 32 or len({m.identifier for m in results}) != len(results):
        return []
    return sorted(results, key=lambda m: not m.primary)


def confirm(monitor):
    import win32api

    label = "主显示器" if monitor.primary else "显示器"
    message = (
        f"已配对的手机请求观看{label} {monitor.name} 的全部画面，包括通知和敏感信息。"
        "\n仅本次允许，最长 10 分钟。锁定电脑可停止观看。是否继续？"
    )
    return win32api.MessageBox(0, message, "Workspace · 只读屏幕", 0x104 | 0x30 | 0x10000) == 6


def encode(image, profile):
    from PIL import Image

    size, quality, _ = PROFILES[profile]
    image.thumbnail((size, size), Image.Resampling.BILINEAR)
    buffer = io.BytesIO()
    image.convert("RGB").save(buffer, "JPEG", quality=quality)
    data = buffer.getvalue()
    if len(data) > 4 * 1024**2:
        raise ValueError("frame too large")
    return len(data).to_bytes(4, "big") + data


def share(identifier, profile, sink, grab):
    fps = PROFILES[profile][2]
    target = next((m for m in monitors() if m.identifier == identifier), None)
    if not target or not confirm(target):
        return
    end = time.monotonic() + 600
    previous = None
    while time.monotonic() < end and target in monitors():
        start = time.monotonic()
        with grab(bbox=target.rect, all_screens=True) as image:
            if image.size != (target.public()["width"], target.public()["height"]):
                return
            data = encode(image, profile)
        if target not in monitors() or time.monotonic() >= end:
            return
        if data != previous:
            sink.write(data)
            sink.flush()
            previous = data
        time.sleep(max(0, 1 / fps - (time.monotonic() - start)))


def main():
    if sys.platform != "win32":
        raise SystemExit(1)
    from PIL import ImageGrab

    # Physical coordinates even on mixed-DPI multi-monitor desktops.
    if not ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4)):
        raise SystemExit(1)
    if sys.argv[1:] == ["list"]:
        items = monitors()
        print(json.dumps(dict(permitted=bool(items), displays=[m.public() for m in items])))
    elif len(sys.argv) == 4 and sys.argv[1] == "stream":

        def watch_parent():
            try:
                os.read(0, 1)
            finally:
                os._exit(0)

        threading.Thread(target=watch_parent, daemon=True).start()
        share(int(sys.argv[2]), sys.argv[3], sys.stdout.buffer, ImageGrab.grab)


if __name__ == "__main__":
    main()
