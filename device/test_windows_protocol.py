import asyncio
import io
import struct
import unittest
from unittest.mock import Mock

from device.windows_pty import MAX_INPUT, consume, validate
from device.windows_terminal import HISTORY, MAX_PENDING, OutputBuffer, Scrollback


def s_header(cols, rows):
    return struct.pack(">cHH", b"S", cols, rows)


def d_frame(payload):
    return struct.pack(">cI", b"D", len(payload)) + payload


class OneByte(io.BytesIO):
    def read(self, n=-1):
        return super().read(1) if n is None or n < 0 or n > 1 else super().read(n)


class BufferTests(unittest.IsolatedAsyncioTestCase):
    async def test_burst_and_final_drain(self):
        buf = OutputBuffer()
        data = "测试\r\n".encode() * 300
        for byte in data:
            self.assertTrue(buf.append(bytes([byte])))
        self.assertTrue(buf.append(b"x" * (MAX_PENDING - len(data))))
        self.assertFalse(buf.append(b"overflow"))
        buf.close(discard=False)
        result = bytearray()
        while chunk := await buf.get():
            self.assertLessEqual(len(chunk), 32768)
            result.extend(chunk)
        self.assertEqual(result, data + b"x" * (MAX_PENDING - len(data)))

    async def test_disconnect_unblocks_reader_and_discards_pending(self):
        buf = OutputBuffer()
        waiting = asyncio.create_task(buf.get())
        await asyncio.sleep(0)
        buf.append(b"private")
        buf.close()
        self.assertIsNone(await asyncio.wait_for(waiting, 1))
        self.assertFalse(buf.append(b"late"))


class ProtocolTests(unittest.TestCase):
    def test_control_bytes_in_size_and_data_lengths(self):
        pty = Mock()
        stream = OneByte(s_header(13, 10) + d_frame(b"x" * 26) + d_frame(b"print\r\n"))
        with self.assertRaises(EOFError):
            consume(pty, stream)
        pty.set_size.assert_called_once_with(13, 10)
        self.assertEqual([c.args[0] for c in pty.write.call_args_list], ["x" * 26, "print\r\n"])

    def test_validate_bounds(self):
        for cols, rows in ((10, 3), (500, 200), (10, 200), (500, 3)):
            validate(cols, rows)
        for cols, rows in ((9, 3), (501, 3), (10, 2), (10, 201)):
            with self.subTest(cols=cols, rows=rows), self.assertRaises(ValueError):
                validate(cols, rows)

    def test_consume_fragmented_unicode_newline(self):
        pty = Mock()
        text = "line\nhéllo 世界🙂"
        stream = OneByte(s_header(20, 10) + d_frame(text.encode()))
        with self.assertRaises(EOFError):
            consume(pty, stream)
        pty.set_size.assert_called_once_with(20, 10)
        pty.write.assert_called_once_with(text)

    def test_consume_repeated_headers(self):
        pty = Mock()
        stream = io.BytesIO(s_header(80, 24) + d_frame(b"one") + s_header(100, 30) + d_frame(b"two\n"))
        with self.assertRaises(EOFError):
            consume(pty, stream)
        self.assertEqual(
            [c.args for c in pty.set_size.call_args_list],
            [(80, 24), (100, 30)],
        )
        self.assertEqual(
            [c.args[0] for c in pty.write.call_args_list],
            ["one", "two\n"],
        )

    def test_consume_rejects_invalid_header_and_lengths(self):
        cases = (
            struct.pack(">cI", b"X", 1),
            struct.pack(">cI", b"D", 0),
            struct.pack(">cI", b"D", MAX_INPUT + 1),
        )
        for data in cases:
            with self.subTest(data=data), self.assertRaises(ValueError):
                consume(Mock(), io.BytesIO(data))

    def test_consume_eof_and_truncation(self):
        pty = Mock()
        cases = (
            b"",
            b"S\x00",
            struct.pack(">cI", b"D", 3) + b"ab",
        )
        for data in cases:
            with self.subTest(data=data), self.assertRaises(EOFError):
                consume(pty, io.BytesIO(data))
        pty.set_size.assert_not_called()
        pty.write.assert_not_called()

    def test_scrollback_strips_csi_and_split_osc(self):
        sb = Scrollback()
        sb.append(b"\x1b[31mred\x1b[0m plain")
        self.assertEqual(sb.text, "red plain")

        sb = Scrollback()
        sb.append(b"\x1b]52;c;YW")
        sb.append(b"Jj\x07ok")
        self.assertEqual(sb.text, "ok")

        sb = Scrollback()
        sb.append(b"\x1b]52;c;YWJj\x1b")
        sb.append(b"\\end")
        self.assertEqual(sb.text, "end")

    def test_scrollback_accepts_split_utf8(self):
        sb = Scrollback()
        for byte in "aé世界🙂".encode("utf-8"):
            sb.append(bytes((byte,)))
        self.assertEqual(sb.text, "aé世界🙂")

    def test_scrollback_keeps_last_history_characters(self):
        sb = Scrollback()
        data = ("0123456789" * (HISTORY // 10 + 2))[: HISTORY + 7]
        sb.append(data.encode())
        expected = data[-HISTORY:] if HISTORY else ""
        self.assertEqual(sb.text, expected)


if __name__ == "__main__":
    unittest.main()
