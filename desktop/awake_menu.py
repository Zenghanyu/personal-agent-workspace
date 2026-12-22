"""An opt-in timer for the computer hosting this window's own node."""

import subprocess
import sys

from PySide6.QtWidgets import QMenu, QPushButton

from desktop import awake


class IdleButton(QPushButton):
    def __init__(self, window):
        super().__init__("防止休眠", window)
        self.owner = window
        self.timer = awake.IdleTimer()
        self.error = None
        self.available = awake.supported()
        self.hide()
        menu = QMenu(self)
        menu.setObjectName("idleMenu")
        self.setMenu(menu)
        menu.addAction("屏幕可以熄灭，电脑继续运行").setEnabled(False)
        menu.addAction("到时或退出后自动结束，建议接电").setEnabled(False)
        menu.addSeparator()
        self.choices = {}
        for hours in awake.HOURS:
            action = menu.addAction(f"保持 {hours} 小时")
            action.triggered.connect(lambda checked=False, h=hours: self.start(h))
            self.choices[hours] = action
        self.sleep_display = menu.addAction("立即熄屏…")
        self.sleep_display.triggered.connect(self.sleep)
        self.end = menu.addAction("提前结束防休眠")
        self.end.triggered.connect(self.stop)
        self.set_active(0)

    def report(self, message=""):
        if message or self.owner.notice.text() == self.error:
            self.owner.notice.setText(message)
        self.error = message

    def set_active(self, seconds):
        for choice in self.choices.values():
            choice.setVisible(not seconds)
        self.end.setVisible(bool(seconds))
        self.sleep_display.setVisible(bool(seconds) and sys.platform == "darwin")
        self.sleep_display.setEnabled(self.can_sleep())
        if seconds:
            minutes = (seconds + 59) // 60
            hours, minutes = divmod(minutes, 60)
            parts = [f"{hours} 小时" if hours else "", f"{minutes} 分钟" if minutes else ""]
            remaining = " ".join(filter(None, parts))
            self.setText(f"防休眠 · 剩余 {remaining}")
            self.setAccessibleName(f"防止休眠，剩余 {remaining}")
        else:
            self.setText("防止休眠")
            self.setAccessibleName("防止休眠")

    def start(self, hours):
        if not self.owner.node.serving or self.owner.closing or self.owner.job or self.timer.request:
            return
        try:
            self.timer.start(hours)
        except (OSError, ValueError, RuntimeError):
            self.report("未能开启防休眠，请检查本机电源管理。")
        else:
            self.report()
        self.refresh()

    def can_sleep(self):
        return (
            self.owner.node.serving and not self.owner.closing and not self.owner.job
            and not self.owner.node.pending and self.timer.request is not None
        )

    def sleep(self):
        if not self.can_sleep() or not self.owner.confirm(
            "现在熄灭 Mac 的显示器？",
            "系统可能同时锁屏。按键即可唤醒显示器。合盖仍可能让电脑睡眠。",
        ):
            return
        # The timer, service or invitation may have changed inside the modal event loop.
        self.refresh()
        if self.can_sleep():
            try:
                awake.displaysleep()
            except (OSError, subprocess.SubprocessError):
                self.report("未能关闭显示器，防休眠计时仍在继续。")
            else:
                self.report()

    def stop(self):
        try:
            self.timer.stop()
        except (OSError, subprocess.SubprocessError):
            self.report("未能提前结束防休眠，到时将自动释放。")
        else:
            self.report()
            self.set_active(0)

    def refresh(self):
        ready = self.available and self.owner.node.serving and not self.owner.closing
        self.setVisible(ready)
        if not ready:
            if self.timer.request:
                self.stop()
            return
        try:
            was_active = self.timer.request is not None
            seconds = self.timer.remaining()
            if was_active and not seconds:
                self.report()
            self.set_active(seconds)
        except (OSError, subprocess.SubprocessError):
            self.stop()
            self.report("防休眠请求已中断，请检查电脑电源状态。")
