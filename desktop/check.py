"""Exercise the installed UI from an isolated home with no active service or pairing."""

import os
import tempfile
from pathlib import Path


def main():
    os.environ["QT_QPA_PLATFORM"] = "offscreen"
    from desktop.__main__ import DesktopNode, QApplication, Window

    app = QApplication(["Workspace"])
    with tempfile.TemporaryDirectory() as tmp:
        home = Path(tmp) / "isolated"
        window = Window(DesktopNode(home))
        window.show()
        app.processEvents()
        if window.grab().isNull() or window.pages.currentIndex() != 0 or home.exists():
            raise SystemExit("Desktop self-check failed")
        window.close()
    print("Workspace desktop self-check passed")


if __name__ == "__main__":
    main()
