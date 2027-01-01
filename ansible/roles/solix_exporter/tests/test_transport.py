import asyncio
import unittest
from unittest.mock import Mock, AsyncMock, patch
from uuid import uuid4
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "files"))

from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from solix_exporter import transport as t, protocol as p
from solix_exporter.collector import Collector
from solix_exporter.config import Config
from solix_exporter.metrics import Metrics
from solix_exporter.protocol import frame, ORDER, REQUEST, NEGOTIATION


class TransportTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.client = AsyncMock()
        self.link = t.Transport(self.client, Mock(client_id=uuid4()))

    async def test_all_disallowed(self):
        for cmd in set(range(65536)) - set(ORDER):
            with self.assertRaises(t.DisallowedCommandError):
                await self.link.request(cmd)
        self.client.write_gatt_char.assert_not_awaited()

    async def test_corrupt_and_wrong_state(self):
        with self.assertRaises(t.DisallowedCommandError):
            await self.link.request(0x4040)
        for raw in (
            b"",
            frame(0x404A, bytes(20), NEGOTIATION),
            frame(0x4001, b"", NEGOTIATION),
            frame(0x4001, bytes(20), REQUEST),
            frame(0x4003, bytes(20), NEGOTIATION),
        ):
            self.link._session.encode = Mock(return_value=raw)
            with self.assertRaises(t.DisallowedCommandError):
                await self.link.request(0x4001)
        self.client.write_gatt_char.assert_not_awaited()

    async def test_order(self):
        self.link._session = Mock()
        self.link._session.receive.return_value = (0, {})
        for cmd in (*ORDER, 0x4040):
            pattern = REQUEST if cmd == 0x4040 else NEGOTIATION
            raw = frame(cmd, bytes(18), pattern)
            self.link._session.encode.return_value = raw
            self.link.notify(None, b"reply")
            await self.link.request(cmd)
            self.client.write_gatt_char.assert_awaited_with(t.WRITE, raw, response=True)
        with self.assertRaises(t.DisallowedCommandError):
            await self.link.request(0x4022)
        self.assertEqual(self.client.write_gatt_char.await_count, 9)

    @patch("solix_exporter.transport.asyncio.sleep")
    @patch("solix_exporter.transport.chrony_synced", return_value=True)
    @patch("solix_exporter.transport.BleakClient")
    @patch("solix_exporter.transport.BleakScanner.find_device_by_filter")
    async def test_discovery_and_encrypted_pair(self, scan, client, synced, sleep):
        config = Config("", uuid4())
        metrics = Metrics()
        device = Mock(address="00:11:22:33:44:55")
        adv = Mock(
            service_uuids=[t.ADVERTISEMENT],
            rssi=-61,
            manufacturer_data={0xFFFF: bytes.fromhex("0100000000000000b11141424304")},
        )

        async def find(matches, timeout):
            self.assertTrue(matches(device, adv))
            return device

        scan.side_effect = find
        ble = client.return_value
        ble.connect = AsyncMock()
        ble.disconnect = AsyncMock()
        ble.start_notify = AsyncMock()
        cipher = AESGCM(p.NEGOTIATION_KEY)
        iv = p.NEGOTIATION_NONCE
        sent = []

        async def write(_, packet, response):
            nonlocal cipher, iv
            _, command, data = p.unpack(packet)
            sent.append(command)
            clear = cipher.decrypt(iv, data, p.AAD)
            notify = ble.start_notify.await_args.args[1]

            def reply(cmd, payload, pattern=p.NEGOTIATION):
                body = cipher.encrypt(iv, payload, p.AAD)
                if cmd == 0xC840:
                    body = bytes([0x11]) + body
                notify(None, p.frame(cmd, body, pattern))

            if command == 0x4003:
                reply(0x4803, bytes.fromhex("00a202fd00a30144"))
            elif command == 0x4021:
                peer = p.Session(uuid4(), lambda: True)
                point = ec.EllipticCurvePublicKey.from_encoded_point(
                    ec.SECP256R1(), bytes([4]) + clear[2:]
                )
                shared = peer.private.exchange(ec.ECDH(), point)
                reply(0x4821, bytes([0]) + peer.payload(0x4021))
                cipher, iv = AESGCM(shared[:16]), shared[16:28]
            elif command == 0x4027:
                reply(0x4827, bytes.fromhex("09a102b400"))
                reply(0x4827, bytes([0]), p.GRANT)
            elif command == 0x4040:
                reply(0xC840, bytes.fromhex("c1020157"), p.TELEMETRY)
            else:
                reply(command | 0x800, bytes([0]))

        ble.write_gatt_char = AsyncMock(side_effect=write)
        with self.assertLogs(level="INFO") as logs:
            result = await asyncio.wait_for(
                Collector(config, metrics, pair=True).run(), 2
            )
        self.assertEqual(result, 0)
        self.assertEqual(sent, list(ORDER))
        self.assertEqual(metrics.snapshot[2]["charge"], 0.87)
        synced.assert_called_once()
        ble.disconnect.assert_awaited_once()
        for message in ("status 09", "status 00", "c840"):
            self.assertIn(message, str(logs.output))
