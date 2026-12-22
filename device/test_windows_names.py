import unittest

from device.windows_files import safe_component


class SafeComponentTests(unittest.TestCase):
    def test_allows_unicode_spaces_and_multiple_dots(self):
        names = (
            "report final.txt",
            "two  spaces.txt",
            "报告 2026.txt",
            "🙂 note.txt",
            "release..v1.txt",
            "console.txt",
            "com10.xlsx",
        )
        for name in names:
            with self.subTest(name=name):
                self.assertTrue(safe_component(name))

    def test_rejects_empty_leading_dot_and_paths(self):
        names = ("", ".", "..", ".hidden", "dir/file.txt", "dir\\file.txt", "file:stream")
        for name in names:
            with self.subTest(name=name):
                self.assertFalse(safe_component(name))

    def test_rejects_reserved_characters_and_controls(self):
        for char in '<>:"/\\|?*':
            with self.subTest(char=char):
                self.assertFalse(safe_component("a" + char + "b"))
        for code in range(32):
            with self.subTest(code=code):
                self.assertFalse(safe_component("a" + chr(code) + "b"))

    def test_rejects_trailing_dot_or_space(self):
        names = ("name.", "name ", "name..", "name  ")
        for name in names:
            with self.subTest(name=name):
                self.assertFalse(safe_component(name))

    def test_rejects_reserved_dos_names(self):
        names = (
            "CON",
            "con",
            "CON.txt",
            "NUL",
            "nul.tar.gz",
            "AUX",
            "PRN.log",
            "COM1",
            "com9.txt",
            "LPT1",
            "lpt9.log",
            "COM¹",
            "COM².txt",
            "LPT³",
            "lpt¹.log",
            "CONIN$",
            "CONOUT$",
            "conin$.txt",
            "CONOUT$.log",
        )
        for name in names:
            with self.subTest(name=name):
                self.assertFalse(safe_component(name))

    def test_rejects_over_240_utf8_bytes(self):
        self.assertTrue(safe_component("a" * 240))
        self.assertFalse(safe_component("a" * 241))
        self.assertTrue(safe_component("é" * 120))
        self.assertFalse(safe_component("é" * 121))
