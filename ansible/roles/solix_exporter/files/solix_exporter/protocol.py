"""SolixBLE PR #103 の encrypted outer と C1000。出典は THIRD_PARTY_NOTICES。"""

import json
import logging
import operator
import time
from functools import reduce
from struct import Struct
from uuid import UUID

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from .time_sync import clock_payload

HEADER = Struct("<2sH3s")
NEGOTIATION = bytes.fromhex("030001")
GRANT = bytes.fromhex("030101")
REQUEST = bytes.fromhex("03000f")
TELEMETRY = bytes.fromhex("03010f")
AAD = bytes.fromhex("3322110077665544bbaa9988ffeeddcc")
ORDER = (0x4001, 0x4003, 0x4029, 0x4005, 0x4021, 0x4022, 0x4027, 0x4040)


# A1762 FW 1.7.1 は採番欄がなく、交渉中は SolixBLE/const.py の公開定数、
# 4821 後は ECDH 由来の鍵と IV を使う。各段階で IV は固定される。
# 定期再接続はセッション鍵の使用時間を制限するだけで、IV 再利用は解消しない。
NEGOTIATION_KEY = bytes.fromhex("b8ff7422955d4eb6d554a2c470280559")
NEGOTIATION_NONCE = bytes.fromhex("6ba3e3f2f3a60f2971ce5d1f")


def frame(command, payload, pattern):
    body = HEADER.pack(b"\xff\x09", 10 + len(payload), pattern)
    body += command.to_bytes(2, "big") + payload
    return body + bytes([reduce(operator.xor, body)])


def unpack(packet):
    if len(packet) < 10 or reduce(operator.xor, packet):
        raise ValueError("長さまたは XOR 不一致")
    magic, size, pattern = HEADER.unpack_from(packet)
    if magic != b"\xff\x09" or size != len(packet):
        raise ValueError("ヘッダー不一致")
    return pattern, int.from_bytes(packet[7:9], "big"), packet[9:-1]


def tlv(tag, value):
    return bytes([tag, len(value)]) + value


def parse(data):
    status = None
    if data and data[0] < 0xA1:
        status, data = data[0], data[1:]
    fields = {}
    while data:
        if len(data) < 2:
            raise ValueError("TLV ヘッダー欠損")
        tag, length = data[:2]
        if tag < 0xA1 or tag in fields or len(data) < length + 2:
            raise ValueError("TLV 不正")
        fields[tag] = data[2 : 2 + length]
        data = data[2 + length :]
    return status, fields


class Fragments:
    def __init__(self):
        self.parts = []
        self.total = None

    def add(self, payload):
        if len(payload) < 2:
            raise ValueError("断片欠損")
        index, total = divmod(payload[0], 16)
        if (
            index != len(self.parts) + 1
            or index > total
            or self.total not in (None, total)
        ):
            raise ValueError("断片順序不正")
        self.total = total
        self.parts.append(payload[1:])
        if index == total:
            data = b"".join(self.parts)
            self.parts.clear()
            self.total = None
            return data
        return None


class Session:
    def __init__(self, client_id: UUID, synchronized):
        if client_id.version != 4:
            raise ValueError("UUID v4 が必要")
        self.client_id = str(client_id).encode("ascii")
        self.synchronized = synchronized
        self.private = ec.generate_private_key(ec.SECP256R1())
        self.fragments = Fragments()
        self.exchanged = False
        self.mtu = b"\x00\xf0"
        self.auth = b""
        self.cipher = AESGCM(NEGOTIATION_KEY)
        self.nonce = NEGOTIATION_NONCE

    def exchange(self, point):
        if self.exchanged or len(point) != 64:
            raise ValueError("鍵交換不正")
        peer = ec.EllipticCurvePublicKey.from_encoded_point(
            ec.SECP256R1(), b"\x04" + point
        )
        secret = self.private.exchange(ec.ECDH(), peer)
        self.cipher = AESGCM(secret[:16])
        self.nonce = secret[16:28]
        self.exchanged = True

    def payload(self, command):
        if command == 0x4021:
            public = self.private.public_key().public_bytes(
                serialization.Encoding.X962,
                serialization.PublicFormat.UncompressedPoint,
            )
            return tlv(0xA1, public[1:])
        if command == 0x4022:
            if not self.exchanged:
                raise ValueError("鍵交換未完了")
            return clock_payload(self.synchronized)
        now = int(time.time()).to_bytes(4, "little")
        stamp = tlv(0xA1, now)
        if command in (0x4001, 0x4029):
            return stamp
        if command == 0x4003:
            return stamp + bytes.fromhex("a30120a40200f0")
        if command == 0x4005:
            return (
                stamp
                + bytes.fromhex("a30120")
                + tlv(0xA4, self.mtu)
                + bytes.fromhex("a50144")
                + self.auth
            )
        if command == 0x4027:
            return stamp + tlv(0xA2, self.client_id)
        if command == 0x4040:
            return bytes.fromhex("a10121fe0503") + now
        raise ValueError("未対応コマンド")

    def encode(self, command):
        if self.exchanged != (command in (0x4022, 0x4027, 0x4040)):
            raise ValueError("鍵交換の段階不一致")
        plain = self.payload(command)
        encrypted = self.cipher.encrypt(self.nonce, plain, AAD)
        return frame(command, encrypted, REQUEST if command == 0x4040 else NEGOTIATION)

    def receive(self, packet, expected):
        pattern, command, data = unpack(packet)
        if command != expected:
            return None
        if command == 0xC840:
            if pattern != TELEMETRY:
                raise ValueError("測定応答の形式不正")
            data = self.fragments.add(data)
            if data is None:
                return None
        elif pattern != NEGOTIATION and not (command == 0x4827 and pattern == GRANT):
            raise ValueError("交渉応答の形式不正")
        return parse(self.cipher.decrypt(self.nonce, data, AAD))

    def accept(self, command, fields):
        if command == 0x4803:
            mtu = fields.get(0xA2, b"")
            method = fields.get(0xA3, b"")
            if len(mtu) != 2 or len(method) != 1 or not method[0] & 0x44:
                raise ValueError("ECDH 能力未確認")
            self.mtu = mtu if any(mtu) else self.mtu
            if 0xA5 in fields:
                if len(fields[0xA5]) != 1:
                    raise ValueError("認証方式不正")
                self.auth = tlv(0xA6, fields[0xA5])
        if command == 0x4821:
            self.exchange(fields.get(0xA1, b""))


# (内部名, 型)。型 1 は 1 byte、型 2 は uint16 LE。
FIELDS = {
    0xA4: ("remaining", 2),
    0xA5: ("input_ac", 2),
    0xA6: ("output_ac", 2),
    0xA7: ("c1", 2),
    0xA8: ("c2", 2),
    0xA9: ("a1", 2),
    0xAA: ("a2", 2),
    0xAD: ("output_dc", 2),
    0xAE: ("input_solar", 2),
    0xAF: ("input_total", 2),
    0xB0: ("output_total", 2),
    0xB3: ("firmware", 2),
    0xBB: ("enabled_ac", 2),
    0xBC: ("source", 1),
    0xBD: ("temperature", 1),
    0xC1: ("charge", 1),
    0xC3: ("health", 1),
    0xCC: ("enabled_dc", 1),
}


class Diagnostics:
    def __init__(self, duration=300):
        self.until = time.monotonic() + duration
        self.previous = {}

    def record(self, tag, raw):
        if time.monotonic() < self.until and self.previous.get(tag) != hash(raw):
            self.previous[tag] = hash(raw)
            logging.info(
                json.dumps(
                    {"tlv": f"{tag:02x}", "length": len(raw), "changed": time.time()}
                )
            )


def telemetry(fields, diagnostics=None):
    values = {}
    for tag, raw in fields.items():
        if tag not in FIELDS:
            if diagnostics and tag not in (0xA1, 0xD0):
                diagnostics.record(tag, raw)
            continue
        name, kind = FIELDS[tag]
        if len(raw) != kind + 1 or raw[0] != kind:
            raise ValueError("測定 TLV 型不一致")
        if name != "temperature" and raw[1:] == b"\xff" * kind:
            continue
        value = int.from_bytes(raw[1:], "little", signed=name == "temperature")
        if name in ("charge", "health"):
            if value > 100:
                continue
            value /= 100
        elif name.startswith("enabled_") and value > 1:
            continue
        elif name == "source":
            value = {0: "none", 1: "dc_solar", 2: "ac"}.get(value, "unknown")
        elif name == "firmware":
            value = ".".join(str(value))
        elif name == "remaining":
            value *= 360
        values[name] = value
    ports = ("c1", "c2", "a1", "a2")
    if all(p in values for p in ports):
        values["output_usb"] = sum(values[p] for p in ports)
    if not values.keys() - {"firmware", *ports}:
        raise ValueError("有効な測定値なし")
    return values
