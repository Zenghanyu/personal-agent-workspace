"""Isolated Windows worker. It communicates only through its parent process's pipes."""

import os
import struct
import sys
import threading
import time
import uuid

READY = b"PAW-ConPTY/1\n"
MAX_INPUT = 256 * 1024


def validate(cols, rows):
    if not (10 <= cols <= 500 and 3 <= rows <= 200):
        raise ValueError("invalid_terminal_size")


def exact(stream, length):
    result = bytearray()
    while len(result) < length:
        data = stream.read(length - len(result))
        if not data:
            raise EOFError
        result += data
    return result


def consume(pty, stream):
    """Resize and data frames stay distinct even when pasting multiple lines."""
    while True:
        kind, value = struct.unpack(">cI", exact(stream, 5))
        if kind == b"S":
            cols, rows = value >> 16, value & 0xFFFF
            validate(cols, rows)
            pty.set_size(cols, rows)
        elif kind == b"D" and 0 < value <= MAX_INPUT:
            pty.write(exact(stream, value).decode("utf-8"))
        else:
            raise ValueError("invalid_terminal_message")


def contain():
    """Assign the worker before spawning any shell. Its job handle is not inheritable."""
    import win32api
    import win32job

    # The pywin32 binding requires a string. Do not share a job across terminals.
    job = win32job.CreateJobObject(None, "Local\\Workspace-" + uuid.uuid4().hex)
    level = win32job.JobObjectExtendedLimitInformation
    limits = win32job.QueryInformationJobObject(job, level)
    limits["BasicLimitInformation"]["LimitFlags"] |= win32job.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    win32job.SetInformationJobObject(job, level, limits)
    win32job.AssignProcessToJobObject(job, win32api.GetCurrentProcess())
    return job


def open_console(cols, rows):
    import win32api
    from winpty import PTY, Backend

    validate(cols, rows)
    exe = os.path.join(win32api.GetSystemDirectory(), "WindowsPowerShell", "v1.0", "powershell.exe")
    if not os.path.isfile(exe):
        raise OSError("PowerShell unavailable")
    pty = PTY(cols, rows, backend=Backend.ConPTY)
    if getattr(sys, "frozen", False):
        # This isolated helper has already loaded winpty. Do not make the
        # system shell and its children search the GUI's private DLL folder.
        import ctypes

        if not ctypes.windll.kernel32.SetDllDirectoryW(None):
            raise ctypes.WinError()
    if not pty.spawn(exe, cmdline=" -NoLogo -NoProfile", cwd=os.getcwd()):
        raise OSError("Failed to start console")
    return pty


def serve():
    if sys.platform != "win32" or len(sys.argv) != 3:
        raise ValueError("Windows terminal worker only")
    import msvcrt

    # The transport contains arbitrary size bytes, including LF, CR and Ctrl-Z.
    for stream in (sys.stdin, sys.stdout):
        msvcrt.setmode(stream.fileno(), os.O_BINARY)
    job = contain()
    pty = open_console(int(sys.argv[1]), int(sys.argv[2]))

    def writer():
        try:
            consume(pty, sys.stdin.buffer)
        except EOFError:
            os._exit(0)
        except ValueError:
            os._exit(21)
        except BaseException:
            os._exit(22)

    threading.Thread(target=writer, daemon=True).start()
    stream = sys.stdout.buffer
    stream.write(READY)
    stream.flush()
    while job:
        try:
            chunk = pty.read(blocking=True)
        except BaseException:
            os._exit(23)
        if chunk:
            stream.write(chunk.encode("utf-8"))
            stream.flush()
        elif pty.iseof() or not pty.isalive():
            # Preserve unexpected native startup failures for the package test.
            status = pty.get_exitstatus()
            if status:
                os._exit(status if status < 2**31 else status - 2**32)
            return
        else:
            time.sleep(0.01)


if __name__ == "__main__":
    try:
        serve()
    except BaseException:
        os._exit(1)
    os._exit(0)
