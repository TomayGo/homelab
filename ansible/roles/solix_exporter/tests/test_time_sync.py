import unittest
from unittest.mock import patch, Mock
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "files"))

from solix_exporter.time_sync import clock_payload, ClockError, chrony_synced


class ClockTests(unittest.TestCase):
    def test_boundary(self):
        now = 1767225600
        self.assertEqual(
            clock_payload(lambda: True, lambda: now),
            bytes.fromhex("a104")
            + now.to_bytes(4, "little")
            + bytes.fromhex("a3047081ffffa505")
            + b"JST-9",
        )
        for stamp, synced in ((now - 1, True), (now, False), (2**32, True)):
            with self.assertRaises(ClockError):
                clock_payload(lambda: synced, lambda: stamp)

    @patch("solix_exporter.time_sync.subprocess.run")
    def test_chrony(self, run):
        for source, leap, result in (
            ("^*", "Normal", True),
            ("^?", "Normal", False),
            ("^*", "Not synchronised", False),
        ):
            run.side_effect = [
                Mock(stdout=source + " local"),
                Mock(stdout="Leap status : " + leap),
            ]
            self.assertEqual(chrony_synced(), result)
        run.side_effect = OSError()
        self.assertFalse(chrony_synced())
