import asyncio
import json
import os
import tempfile
import unittest
from unittest.mock import AsyncMock, Mock, patch, call
from uuid import uuid4
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "files"))

from prometheus_client import generate_latest
from solix_exporter.collector import Collector, ApprovalExpired
from solix_exporter.config import Config, load
from solix_exporter.metrics import Metrics
from solix_exporter.protocol import ORDER
from solix_exporter.time_sync import ClockError


class MetricTests(unittest.TestCase):
    def test_stale(self):
        now = Mock(return_value=0)
        m = Metrics(clock=now)

        def scrape():
            return generate_latest(m.registry).decode()

        self.assertIn("solix_telemetry_valid 0.0", scrape())
        m.connected = m.authenticated = True
        m.rssi = -58
        m.success(
            dict(
                charge=0.7,
                health=0.95,
                temperature=21,
                remaining=600,
                source="ac",
                input_ac=3,
                output_usb=2,
                enabled_ac=1,
                firmware="1.7.1",
            )
        )
        m.disconnected()
        now.return_value = 74.999
        data = scrape()
        self.assertIn("solix_ble_connected 0.0", data)
        self.assertIn("solix_telemetry_valid 1.0", data)
        self.assertIn('solix_remaining_time_seconds{mode="charge"} 600.0', data)
        self.assertIn("solix_device_temperature_celsius 21.0", data)
        self.assertIn('solix_device_info{firmware="1.7.1",model="A1762"} 1.0', data)
        now.return_value = 75
        data = scrape()
        self.assertIn("solix_telemetry_valid 0.0", data)
        for key in (
            "battery",
            "temperature",
            "remaining",
            "source",
            "output",
            "input",
            "rssi",
            "device_info",
        ):
            self.assertNotIn(key, data)
        m.success(dict(charge=0.5, source="unknown"))
        self.assertNotIn('source="ac"', scrape())
        self.assertNotIn("temperature", scrape())

    def test_config(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "device.json"
            path.write_text(json.dumps(dict(mac="00:11:22:33:44:55")))
            with self.assertRaises(KeyError):
                load(path)
            config = load(path, True)
            self.assertEqual(config.client_id.version, 4)
            self.assertEqual(config, load(path, True))
            self.assertNotIn("client_id", path.read_text())
            path.write_text("{}")
            self.assertEqual(load(path).client_id, config.client_id)
            self.assertEqual(load(path).session_max_age_seconds, 86400)
            with self.assertRaises(ValueError):
                Config("", config.client_id, session_max_age_seconds=0)
            if os.name == "posix":
                self.assertEqual(
                    (path.parent / "client_id").stat().st_mode & 0o777, 0o600
                )
            for timeout in (59, 91):
                with self.assertRaises(ValueError):
                    Config(config.mac, config.client_id, timeout)


class CollectorTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.metrics = Metrics()
        self.c = Collector(
            Config("00:11:22:33:44:55", uuid4()), self.metrics, pair=True
        )
        self.link = Mock(lost=asyncio.Event(), request=AsyncMock())

    @patch("solix_exporter.collector.connect")
    async def test_session_rotation(self, connect):
        self.c.pair = False
        self.c.config = Config("", uuid4(), session_max_age_seconds=1)
        first = AsyncMock()
        first.__aenter__.return_value = self.link
        connect.side_effect = [first, asyncio.CancelledError()]
        self.link.request.side_effect = [(0, {})] * 7 + [(None, {0xC1: b"\x01\x32"})]
        with self.assertRaises(asyncio.CancelledError):
            await self.c.run()
        first.__aexit__.assert_awaited_once()
        self.assertEqual(connect.call_count, 2)
        self.assertEqual(self.link.request.await_args_list, [call(x) for x in ORDER])

    async def test_approval(self):
        self.link.request.side_effect = [(0, {})] * 6 + [
            (9, {0xA1: b"\xb4\x00"}),
            (9, {}),
            (0, {}),
            (None, {0xC1: b"\x01\x32"}),
        ]
        await self.c.session(self.link)
        self.assertEqual(
            self.link.request.await_args_list,
            [call(x) for x in ORDER[:-1]]
            + [call(0x4027, wait_only=True)] * 2
            + [call(0x4040)],
        )
        self.assertTrue(self.metrics.authenticated)
        self.assertFalse(self.metrics.pairing)
        self.assertEqual(self.metrics.snapshot[2]["charge"], 0.5)

    async def test_expired(self):
        self.link.request.side_effect = [(0, {})] * 6 + [(9, {}), TimeoutError()]
        with self.assertRaises(ApprovalExpired):
            await self.c.session(self.link)
        self.assertTrue(self.metrics.pairing)
        self.assertFalse(self.metrics.authenticated)

    async def test_multiple_polls(self):
        self.c.pair = False
        self.c.delay = 80
        self.link.request.side_effect = (
            [(0, {})] * 7 + [(None, {0xC1: b"\x01\x32"})] * 3 + [ConnectionError()]
        )
        self.link.lost.wait = AsyncMock(side_effect=TimeoutError())
        with self.assertRaises(ConnectionError):
            await self.c.session(self.link)
        self.assertEqual(self.c.delay, 5)
        self.assertEqual(
            self.link.request.await_args_list,
            [call(x) for x in ORDER] + [call(0x4040)] * 3,
        )

    @patch("solix_exporter.collector.random.uniform", return_value=1)
    @patch("solix_exporter.collector.asyncio.sleep")
    @patch("solix_exporter.collector.connect")
    async def test_backoff(self, connect, sleep, _):
        connect.side_effect = [ClockError()] * 8 + [asyncio.CancelledError()]
        with self.assertRaises(asyncio.CancelledError):
            await self.c.run()
        self.assertEqual(
            sleep.await_args_list, [call(x) for x in (5, 10, 20, 40, 80, 160, 300, 300)]
        )
        self.assertEqual(
            self.metrics.registry.get_sample_value(
                "solix_poll_errors_total", {"reason": "clock"}
            ),
            8,
        )
