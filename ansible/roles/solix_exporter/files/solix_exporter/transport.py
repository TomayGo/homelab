import asyncio
from contextlib import asynccontextmanager

from bleak import BleakClient, BleakScanner

from .protocol import NEGOTIATION, ORDER, REQUEST, Session, unpack
from .time_sync import chrony_synced

ALLOWED_COMMAND_IDS = frozenset(
    {0x4001, 0x4003, 0x4029, 0x4005, 0x4021, 0x4022, 0x4027, 0x4040}
)
ADVERTISEMENT = "0000ff09-0000-1000-8000-00805f9b34fb"
SERVICE = "8c850001-0302-41c5-b46e-cf057c562025"
WRITE = "8c850002-0302-41c5-b46e-cf057c562025"
NOTIFY = "8c850003-0302-41c5-b46e-cf057c562025"


class DisallowedCommandError(ValueError):
    pass


class Transport:
    def __init__(self, client, config):
        self._client = client
        self._session = Session(config.client_id, chrony_synced)
        self._queue = asyncio.Queue(64)
        self._stage = 0
        self._busy = False
        self.lost = asyncio.Event()

    def notify(self, _, data):
        if self._queue.full():
            self.disconnect()
        else:
            self._queue.put_nowait(bytes(data))

    def disconnect(self):
        self.lost.set()
        if not self._queue.full():
            self._queue.put_nowait(None)

    async def _send(self, command):
        if command not in ALLOWED_COMMAND_IDS or command != ORDER[self._stage]:
            raise DisallowedCommandError
        packet = self._session.encode(command)
        try:
            pattern, actual, body = unpack(packet)
        except (ValueError, TypeError) as exc:
            raise DisallowedCommandError from exc
        expected = REQUEST if command == 0x4040 else NEGOTIATION
        if (
            actual not in ALLOWED_COMMAND_IDS
            or actual != command
            or actual != ORDER[self._stage]
            or pattern != expected
            or len(body) <= 16
        ):
            raise DisallowedCommandError
        await self._client.write_gatt_char(WRITE, packet, response=True)

    async def _reply(self, expected):
        while True:
            packet = await self._queue.get()
            if packet is None or self.lost.is_set():
                raise ConnectionError
            response = self._session.receive(packet, expected)
            if response is not None:
                return response

    async def request(self, command, *, wait_only=False):
        if (
            self._busy
            or command not in ALLOWED_COMMAND_IDS
            or command != ORDER[self._stage]
        ):
            raise DisallowedCommandError
        if wait_only and command != 0x4027:
            raise DisallowedCommandError
        self._busy = True
        try:
            expected = 0xC840 if command == 0x4040 else command | 0x0800
            if not wait_only:
                await self._send(command)
            status, fields = await self._reply(expected)
            if command == 0x4027 and status == 9:
                return status, fields
            if status != 0 and not (expected == 0xC840 and status is None):
                raise ValueError("応答ステータス異常")
            self._session.accept(expected, fields)
            self._stage = min(self._stage + 1, len(ORDER) - 1)
            return status, fields
        finally:
            self._busy = False


@asynccontextmanager
async def connect(config, metrics):
    def matches(device, adv):
        record = adv.manufacturer_data.get(0xFFFF, b"")
        if (
            (not config.mac or device.address.lower() == config.mac.lower())
            and (not config.device_name or adv.local_name == config.device_name)
            and ADVERTISEMENT in adv.service_uuids
            and (len(record), record[:1]) in ((14, b"\x01"), (15, b"\x02"))
            and record[8:10] == b"\xb1\x11"
            and record[-1] & 4
        ):
            metrics.rssi = adv.rssi
            return True
        return False

    device = await BleakScanner.find_device_by_filter(matches, timeout=15)
    if device is None:
        raise TimeoutError

    def disconnected(_):
        metrics.disconnected()
        link.disconnect()

    client = BleakClient(device, disconnected_callback=disconnected)
    link = Transport(client, config)
    try:
        async with asyncio.timeout(15):
            await client.connect()
            service = client.services.get_service(SERVICE)
            if not service or not all(
                service.get_characteristic(c) for c in (WRITE, NOTIFY)
            ):
                raise ConnectionError
            metrics.connected = True
            await client.start_notify(NOTIFY, link.notify)
        await asyncio.sleep(2)
        yield link
    finally:
        metrics.disconnected()
        if client.is_connected:
            async with asyncio.timeout(5):
                await client.disconnect()
