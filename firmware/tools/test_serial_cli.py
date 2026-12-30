"""シリアル応答を失った場合の送信回数を、実機をつながず確認する。"""
import unittest
from unittest.mock import patch

import serial_cli


class SerialRetryTests(unittest.TestCase):
    def test_lost_reply_does_not_repeat_a_volume_press(self):
        for line, sends in [("HEX 0B 02", 1), ("hex 0b01", 1), ("STATUS", 2)]:
            with self.subTest(line=line), \
                    patch("sys.argv", ["serial_cli", "--port", "fake", *line.split()]), \
                    patch.object(serial_cli, "open_port"), \
                    patch.object(serial_cli, "send_line") as send, \
                    patch.object(serial_cli, "read_lines", return_value=0):
                self.assertEqual(serial_cli.main(), 1)
                self.assertEqual(send.call_count, sends)


if __name__ == "__main__":
    unittest.main()
