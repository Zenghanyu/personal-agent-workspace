"""No tests access an actual display or open a consent dialog."""

import importlib.util
import io
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

from device import windows_screen as screen
from device.access import capabilities
from device.config import Settings


class WindowsScreenTests(unittest.TestCase):
    def setUp(self):
        self.target = screen.Monitor("screen2", (-1920, 0, 0, 1080), False)
        self.sink = io.BytesIO()

    def test_display_binding(self):
        item = self.target
        self.assertEqual(item.public()["width"], 1920)
        self.assertNotEqual(item.identifier, screen.Monitor("other", item.rect, False).identifier)
        self.assertNotEqual(
            item.identifier, screen.Monitor(item.name, (0, 0, 1920, 1080), False).identifier
        )
        self.assertNotIn("screen2", str(item.public()))

    def test_windows_requires_explicit_builtin_worker(self):
        with (
            patch("device.access.sys", SimpleNamespace(platform="win32")),
            patch.object(screen, "supported", return_value=True),
        ):
            self.assertNotIn("screen", capabilities(Settings()))
            self.assertNotIn(
                "screen", capabilities(Settings(capture=screen.WORKER.with_name("other.py")))
            )
            self.assertIn("screen", capabilities(Settings(capture=screen.WORKER)))
            with patch.object(screen, "supported", return_value=False):
                self.assertNotIn("screen", capabilities(Settings(capture=screen.WORKER)))

    def test_refusal_or_lost_desktop_prevents_capture(self):
        for choices, answer in [([[]], True), ([[self.target]], False), ([[self.target], []], True)]:
            with (
                patch.object(screen, "monitors", side_effect=choices),
                patch.object(screen, "confirm", return_value=answer),
            ):
                grab = Mock()
                screen.share(self.target.identifier, "balanced", self.sink, grab)
                grab.assert_not_called()
                self.assertFalse(self.sink.getvalue())

    def test_deadline_after_consent(self):
        with (
            patch.object(screen, "monitors", return_value=[self.target]),
            patch.object(screen, "confirm", return_value=True),
            patch.object(screen, "time", monotonic=Mock(side_effect=[10, 610])),
        ):
            grab = Mock()
            screen.share(self.target.identifier, "economy", self.sink, grab)
            grab.assert_not_called()

    def test_discard_on_lock_during_encoding(self):
        with (
            patch.object(screen, "monitors", side_effect=[[self.target], [self.target], []]),
            patch.object(screen, "confirm", return_value=True),
            patch.object(screen, "encode", return_value=b"sample"),
        ):
            grab = Mock()
            grab.return_value = unittest.mock.MagicMock()
            grab.return_value.__enter__.return_value.size = (1920, 1080)
            screen.share(self.target.identifier, "detail", self.sink, grab)
            grab.assert_called_once_with(bbox=self.target.rect, all_screens=True)
            self.assertEqual(self.sink.getvalue(), b"")

    @unittest.skipUnless(importlib.util.find_spec("PIL"), "Optional Pillow")
    def test_wire_profiles_and_unchanged_frame(self):
        from PIL import Image

        for name, side in [("economy", 768), ("balanced", 1280), ("detail", 1920)]:
            sink = io.BytesIO()
            grab = Mock(side_effect=lambda **kw: Image.new("RGB", (1920, 1080), "blue"))
            with (
                patch.object(screen, "monitors", side_effect=[[self.target]] * 5 + [[]]),
                patch.object(screen, "confirm", return_value=True),
                patch.object(screen.time, "sleep"),
            ):
                screen.share(self.target.identifier, name, sink, grab)
            self.assertEqual(grab.call_count, 2)
            data = sink.getvalue()
            self.assertEqual(int.from_bytes(data[:4], "big"), len(data) - 4)
            with Image.open(io.BytesIO(data[4:])) as image:
                self.assertEqual(image.format, "JPEG")
                self.assertEqual(image.width, side)
                image.verify()
