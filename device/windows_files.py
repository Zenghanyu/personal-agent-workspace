"""Private Windows delivery directories and handle-based upload publication on local NTFS."""

import ctypes
import importlib.util
import os
import re
import stat
import sys
from contextlib import ExitStack, contextmanager
from pathlib import Path

PART = re.compile(r"\.[0-9a-f]{64}\.part")
SLOT = re.compile(r"\.paw-job-[0-9a-f]{32}")
DEVICE = re.compile(r"CON|NUL|AUX|PRN|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9¹²³]", re.I)


def safe_component(name):
    return bool(
        name
        and name.isprintable()
        and not name.startswith(".")
        and not name.endswith((" ", "."))
        and len(name.encode("utf-8")) <= 240
        and not any(c in '<>:"/\\|?*' for c in name)
        and not DEVICE.fullmatch(name.partition(".")[0].rstrip())
    )


def supported():
    return (
        sys.platform == "win32"
        and sys.version_info >= (3, 13)
        and all(importlib.util.find_spec(name) is not None for name in ("win32file", "win32security"))
    )


@contextmanager
def native_errors():
    import pywintypes

    try:
        yield
    except pywintypes.error as exc:
        raise ctypes.WinError(exc.winerror) from exc


def private(handle):
    """Reject delivery folders with access allowed to unrelated Windows accounts."""
    import win32api
    import win32security as sec

    descriptor = sec.GetSecurityInfo(
        handle, sec.SE_FILE_OBJECT, sec.OWNER_SECURITY_INFORMATION | sec.DACL_SECURITY_INFORMATION
    )
    acl = descriptor.GetSecurityDescriptorDacl()
    token = sec.OpenProcessToken(win32api.GetCurrentProcess(), 8)
    try:
        user = sec.GetTokenInformation(token, sec.TokenUser)[0]
        owner = sec.GetTokenInformation(token, sec.TokenOwner)
    finally:
        token.Close()
    sid = sec.ConvertSidToStringSid
    if acl is None or sid(descriptor.GetSecurityDescriptorOwner()) not in {sid(user), sid(owner)}:
        raise PermissionError("Expected a private directory")
    trusted = {sid(user), sid(owner), "S-1-5-18", "S-1-5-32-544", "S-1-3-0", "S-1-3-4"}
    for i in range(acl.GetAceCount()):
        ace = acl.GetAce(i)
        kind = ace[0][0]
        if kind == sec.ACCESS_DENIED_ACE_TYPE:
            continue
        if kind != sec.ACCESS_ALLOWED_ACE_TYPE or sid(ace[-1]) not in trusted:
            raise PermissionError("Unexpected Windows file permissions")


@contextmanager
def directory(root, parent=None):
    """Pin ancestors against rename, rejecting junctions and other reparse points."""
    import win32api
    import win32file as api

    if parent is not None:
        if not SLOT.fullmatch(str(root)):
            raise ValueError("Invalid task directory")
        path = parent / root
        first = path
    else:
        path = Path(root)
        if not re.fullmatch(r"[A-Za-z]:", path.drive) or not path.is_absolute() or not path.name:
            raise PermissionError("A local directory is required")
        first = Path(path.anchor)
    with native_errors(), ExitStack() as stack:
        if api.GetDriveType(path.anchor) != 3 or win32api.GetVolumeInformation(path.anchor)[4] != "NTFS":
            raise PermissionError("A fixed NTFS directory is required")
        current = first
        for name in path.parts[1:] if parent is None else (None,):
            if name is not None:
                if name in {".", ".."} or name.endswith((" ", ".")) or ":" in name:
                    raise PermissionError("Invalid directory")
                current = current / name
            final = current == path
            # Request LIST_DIRECTORY too. Attribute-only opens do not take a data
            # sharing lock, so omitting SHARE_DELETE alone would still allow rename.
            handle = api.CreateFile(
                str(current), 0x81 | (0x20000 if final else 0), 3, None, 3, 0x02000000 | 0x00200000, None
            )
            stack.callback(handle.Close)
            attrs = api.GetFileInformationByHandle(handle)[0]
            if not attrs & stat.FILE_ATTRIBUTE_DIRECTORY or attrs & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                raise PermissionError("Unsafe directory")
            if final:
                private(handle)
        yield path


@contextmanager
def open_file(directory, name, *, partial=False, create=False):
    import msvcrt

    import win32file as api

    if not (PART.fullmatch(name) if partial else safe_component(name)):
        raise ValueError("Invalid name")
    with native_errors():
        # Readers disallow changes and renames while hashing. Part writers are exclusive.
        access = 0x80000000 | (0x40000000 | 0x10000 if partial else 0)
        handle = api.CreateFile(
            str(directory / name),
            access,
            0 if partial else 1,
            None,
            4 if create else 3,
            0x00200000,
            None,
        )
        try:
            details = api.GetFileInformationByHandle(handle)
            attrs = details[0]
            disallowed = stat.FILE_ATTRIBUTE_DIRECTORY | stat.FILE_ATTRIBUTE_REPARSE_POINT
            if not partial:
                disallowed |= stat.FILE_ATTRIBUTE_HIDDEN | stat.FILE_ATTRIBUTE_SYSTEM
            if attrs & disallowed or details[7] != 1 or api.GetFileType(handle) != 1:
                raise PermissionError("Not a standalone file")
            private(handle)
            flags = os.O_BINARY | (os.O_RDWR if partial else os.O_RDONLY)
            fd = msvcrt.open_osfhandle(int(handle), flags)
        except BaseException:
            handle.Close()
            raise
        handle.Detach()  # ownership passes to the CRT descriptor
        with os.fdopen(fd, "r+b" if partial else "rb") as stream:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                raise PermissionError("Not a regular file")
            yield stream, info


def set_handle_info(handle, kind, info):
    from ctypes import wintypes as w

    change = ctypes.WinDLL("kernel32", use_last_error=True).SetFileInformationByHandle
    change.argtypes = [w.HANDLE, ctypes.c_int, w.LPVOID, w.DWORD]
    change.restype = w.BOOL
    if not change(handle, kind, ctypes.byref(info), ctypes.sizeof(info)):
        raise ctypes.WinError(ctypes.get_last_error())


def discard_empty(parent, name, version):
    import win32file as api

    if not SLOT.fullmatch(name):
        raise PermissionError("Invalid task directory")
    folder = parent / name
    with native_errors():
        handle = api.CreateFile(str(folder), 0x10080, 3, None, 3, 0x02000000 | 0x00200000, None)
        try:
            attrs = api.GetFileInformationByHandle(handle)[0]
            if not attrs & stat.FILE_ATTRIBUTE_DIRECTORY or attrs & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                return
            info = folder.stat(follow_symlinks=False)
            if (info.st_dev, info.st_ino) == version:
                # The kernel refuses to delete a non-empty directory.
                set_handle_info(int(handle), 4, ctypes.c_int(1))
        finally:
            handle.Close()


def set_info(stream, kind, info):
    import msvcrt

    set_handle_info(msvcrt.get_osfhandle(stream.fileno()), kind, info)


def discard(stream):
    set_info(stream, 4, ctypes.c_int(1))  # FileDispositionInfo, delete on close


def publish(stream, directory, name):
    """Rename the exact checked handle without ever replacing a destination."""
    from ctypes import wintypes as w

    if not safe_component(name):
        raise ValueError("Invalid name")
    target = str(directory / name).encode("utf-16-le")

    class Rename(ctypes.Structure):
        _fields_ = [
            ("flags", w.DWORD),
            ("root", w.HANDLE),
            ("length", w.DWORD),
            ("name", ctypes.c_char * (len(target) + 2)),
        ]

    info = Rename()
    info.length = len(target)
    ctypes.memmove(ctypes.addressof(info) + Rename.name.offset, target, len(target))
    set_info(stream, 3, info)  # FileRenameInfo. Zero flags prohibit replacement.
