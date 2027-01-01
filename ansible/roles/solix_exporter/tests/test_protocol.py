import unittest
from uuid import uuid4
from unittest.mock import patch

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "files"))

from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.exceptions import InvalidTag
from solix_exporter import protocol as p


class ProtocolTests(unittest.TestCase):
    def setUp(self):
        self.session = p.Session(uuid4(), lambda: True)

    def test_upstream_4801(self):
        # SolixBLE tests/const.py の交渉応答
        packet = bytes.fromhex(
            "ff091e000300014801ab273ed3e27270c3f4d676ac7d69a00572793732a6"
        )
        self.assertEqual(self.session.receive(packet, 0x4801), (0, {0xA1: bytes([1])}))

    def test_header(self):
        packet = p.frame(0x4001, b"abc", p.NEGOTIATION)
        self.assertEqual(packet[:-1].hex(), "ff090d000300014001616263")
        self.assertEqual(p.unpack(packet), (p.NEGOTIATION, 0x4001, b"abc"))
        for bad in (packet[:-1], packet + b"x", packet[:5] + b"z" + packet[6:], b""):
            with self.assertRaises(ValueError):
                p.unpack(bad)

    @patch("solix_exporter.protocol.time.time", return_value=0x12345678)
    def test_payloads(self, _):
        s = self.session
        s.accept(
            0x4803, p.parse(bytes.fromhex("00a10102a202fd00a30144a40101a50102"))[1]
        )
        for cmd, suffix in (
            (0x4001, ""),
            (0x4003, "a30120a40200f0"),
            (0x4029, ""),
            (0x4005, "a30120a402fd00a50144a60102"),
        ):
            self.assertEqual(s.payload(cmd).hex(), "a10478563412" + suffix)
        self.assertEqual(
            s.payload(0x4027), bytes.fromhex("a10478563412a224") + s.client_id
        )
        self.assertEqual(len(s.client_id), 36)
        self.assertEqual(s.payload(0x4040).hex(), "a10121fe050378563412")

    def establish(self, session, peer):
        session.accept(0x4821, {0xA1: peer.payload(0x4021)[2:]})
        pub = ec.EllipticCurvePublicKey.from_encoded_point(
            ec.SECP256R1(), b"\x04" + session.payload(0x4021)[2:]
        )
        return peer.private.exchange(ec.ECDH(), pub)

    @patch("solix_exporter.protocol.time.time", return_value=1800000000)
    def test_vendor_iv_and_new_session_keys(self, _):
        peer = p.Session(uuid4(), lambda: True)
        pairs = set()
        for _ in range(3):
            s = p.Session(uuid4(), lambda: True)
            for cmd in p.ORDER[:5]:
                packet = s.encode(cmd)
                clear = AESGCM(p.NEGOTIATION_KEY).decrypt(
                    p.NEGOTIATION_NONCE, p.unpack(packet)[2], p.AAD
                )
                self.assertEqual(clear, s.payload(cmd))
            secret = self.establish(s, peer)
            self.assertNotIn((secret[:16], s.nonce), pairs)
            pairs.add((secret[:16], s.nonce))
            self.assertEqual(s.nonce, secret[16:28])
            for cmd in (0x4022, 0x4027, 0x4040, 0x4040):
                clear = AESGCM(secret[:16]).decrypt(
                    s.nonce, p.unpack(s.encode(cmd))[2], p.AAD
                )
                if cmd != 0x4022:
                    self.assertEqual(clear, s.payload(cmd))

    def test_fragmented_gcm(self):
        s = self.session
        key = self.establish(s, p.Session(uuid4(), lambda: True))
        body = AESGCM(key[:16]).encrypt(
            key[16:28], bytes.fromhex("a10131c1020157"), p.AAD
        )

        def receive(raw):
            return s.receive(p.frame(0xC840, raw, p.TELEMETRY), 0xC840)

        self.assertIsNone(receive(b"\x12" + body[:8]))
        _, fields = receive(b"\x22" + body[8:])
        self.assertEqual(p.telemetry(fields), {"charge": 0.87})
        with self.assertRaises(InvalidTag):
            receive(b"\x11" + body[:-1] + bytes([body[-1] ^ 1]))
        with self.assertRaises(ValueError):
            receive(b"\x22" + body)

    def test_telemetry(self):
        data = bytes.fromhex(
            "a403020800a503020100a603020300bb03020100bc020102bd0201fdc1020157c3020164cc020100b30302ab00"
        )
        fields = p.parse(data)[1]
        fields.update({k: b"\x02\x01\x00" for k in range(0xA7, 0xAB)})
        self.assertEqual(
            p.telemetry(fields),
            dict(
                remaining=2880,
                input_ac=1,
                output_ac=3,
                enabled_ac=1,
                source="ac",
                temperature=-3,
                charge=0.87,
                health=1,
                enabled_dc=0,
                firmware="1.7.1",
                c1=1,
                c2=1,
                a1=1,
                a2=1,
                output_usb=4,
            ),
        )
        fields[0xA4] = bytes.fromhex("02ffff")
        self.assertNotIn("remaining", p.telemetry(fields))

    def test_invalid_and_unknown(self):
        for raw in ("a1", "a30201", "a10101a10102"):
            with self.assertRaises(ValueError):
                p.parse(bytes.fromhex(raw))
        with self.assertRaises(ValueError):
            p.telemetry({0xC1: b"\x02\x01"})
        with self.assertLogs(level="INFO") as log:
            p.telemetry({0xC1: b"\x01\x64", 0xE1: b"private"}, p.Diagnostics())
        self.assertNotIn("private", str(log.output))
        self.assertIn("e1", str(log.output))
