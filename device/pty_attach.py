"""Make the slave PTY the controlling terminal of this new process session."""

import fcntl
import os
import sys
import termios

if __name__ == "__main__":
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
    os.execvp("tmux", ["tmux", *sys.argv[1:]])
