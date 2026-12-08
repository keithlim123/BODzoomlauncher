from datetime import datetime
import logging
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import auto_zoom as az


class AutoZoomTests(unittest.TestCase):
    def setUp(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(az, "ROOT", Path(folder)):
            example = Path(__file__).resolve().parents[1] / "config.example.json"
            (az.ROOT / "config.json").write_bytes(example.read_bytes())
            self.config, self.url, self.params = az.load_config()

    def test_missed_schedule(self):
        for hour, minute, second, expected in ((0, 0, 0, True), (0, 10, 59, True),
                                              (0, 11, 0, False), (23, 59, 59, False)):
            with self.subTest(hour=hour, minute=minute):
                self.assertEqual(
                    az.inside_window(self.config, datetime(2026, 12, 8, hour, minute, second, tzinfo=az.ZONE)),
                    expected)

    def test_link_formats(self):
        native = az.urlsplit(az.join_url(self.url, {"pwd": ["test+token"]}, True))
        self.assertEqual(native.scheme, "zoommtg")
        self.assertEqual(az.parse_qs(native.query), {"action": ["join"], "confno": ["12345678901"],
                                                    "pwd": ["test+token"]})
        self.assertEqual(az.join_url(self.url, self.params, False), self.url._replace(fragment="").geturl())

    def test_concurrent_lock(self):
        with tempfile.TemporaryDirectory() as folder:
            name = Path(folder) / "join.lock"
            with name.open("a") as first, name.open("a") as second:
                self.assertTrue(az.acquire(first))
                self.assertFalse(az.acquire(second))

    def test_duplicate_dispatch_logs_skip(self):
        args = type("Args", (), {"join_now": True})
        with tempfile.TemporaryDirectory() as folder, patch.object(az, "LOGS", Path(folder)):
            az.write_json(az.LOGS / "last_dispatch.json", {"date": az.now().date().isoformat()})
            with self.assertLogs(level=logging.INFO) as entries, patch("auto_zoom.command") as command:
                self.assertEqual(az.dispatch(args, self.config, self.url, self.params, None, None), 0)
            self.assertIn("Skipped duplicate dispatch", entries.output[0])
            command.assert_not_called()

    @patch("auto_zoom.time.sleep")
    @patch("auto_zoom.socket.create_connection", side_effect=OSError)
    def test_network_failure_retries_then_logs(self, connect, sleep):
        with self.assertLogs(level=logging.WARNING) as entries:
            self.assertFalse(az.online(self.url.hostname, lambda: True))
        self.assertEqual(connect.call_count, 4)
        self.assertIn("(4/4)", entries.output[-1])


if __name__ == "__main__":
    unittest.main()
