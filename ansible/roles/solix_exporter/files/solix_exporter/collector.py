import asyncio
import logging
import random
import time

from bleak.exc import BleakError
from cryptography.exceptions import InvalidTag

from .protocol import Diagnostics, ORDER, telemetry
from .time_sync import ClockError
from .transport import connect, DisallowedCommandError


class ApprovalExpired(Exception):
    pass


class Collector:
    def __init__(self, config, metrics, pair=False, dump_tlv=False):
        self.config = config
        self.metrics = metrics
        self.pair = pair
        self.diagnostics = Diagnostics() if dump_tlv else None
        self.delay = 5

    async def authorize(self, link):
        for command in ORDER[:-1]:
            async with asyncio.timeout(5):
                status, fields = await link.request(command)
        if status == 9:
            self.metrics.pairing = True
            window = fields.get(0xA1, b"\xb4\x00")
            seconds = (
                min(180, int.from_bytes(window, "little")) if len(window) == 2 else 0
            )
            logging.warning(
                "status 09 solix_pairing_required=1 IoT ボタンを 1 回短押ししてください（期限 %d 秒）",
                seconds,
            )
            try:
                async with asyncio.timeout(seconds):
                    while status == 9:
                        status, _ = await link.request(0x4027, wait_only=True)
            except (TimeoutError, ConnectionError) as exc:
                raise ApprovalExpired from exc
        if status != 0:
            raise ValueError("未承認")
        logging.info("4027 status 00")
        self.metrics.pairing = False
        self.metrics.authenticated = True

    async def session(self, link):
        loop = asyncio.get_running_loop()
        deadline = loop.time() + self.config.session_max_age_seconds
        await self.authorize(link)
        consecutive = 0
        while not link.lost.is_set():
            if not self.pair and loop.time() >= deadline:
                return
            start = time.monotonic()
            async with asyncio.timeout(5):
                _, fields = await link.request(0x4040)
            self.metrics.duration.observe(time.monotonic() - start)
            self.metrics.success(telemetry(fields, self.diagnostics))
            consecutive += 1
            if consecutive >= 3:
                self.delay = 5
            if self.pair:
                logging.info(
                    "c840 受信確認。systemctl enable --now solix-ble-exporter.service で収集を開始できます"
                )
                return
            try:
                next_poll = (
                    loop.time()
                    + self.config.poll_interval_seconds
                    - (time.monotonic() - start)
                )
                async with asyncio.timeout_at(min(next_poll, deadline)):
                    await link.lost.wait()
            except TimeoutError:
                continue
        raise ConnectionError

    async def run(self):
        while True:
            try:
                async with connect(self.config, self.metrics) as link:
                    await self.session(link)
                if self.pair:
                    return 0
                logging.info("セッション期限に達したため再接続します")
                self.metrics.reconnects.inc()
            except DisallowedCommandError:
                self.metrics.errors.labels("unsafe").inc()
                logging.error("許可外の送信を拒否しました")
                return 2
            except (
                ApprovalExpired,
                TimeoutError,
                ClockError,
                ConnectionError,
                BleakError,
                OSError,
                ValueError,
                InvalidTag,
            ) as exc:
                self.metrics.disconnected()
                reason = next(
                    (
                        name
                        for kind, name in (
                            (ApprovalExpired, "approval"),
                            (ClockError, "clock"),
                            (TimeoutError, "timeout"),
                            (InvalidTag, "authentication"),
                            (ValueError, "protocol"),
                        )
                        if isinstance(exc, kind)
                    ),
                    "ble",
                )
                self.metrics.errors.labels(reason).inc()
                logging.warning("収集失敗 %s", reason)
                if self.metrics.pairing:
                    logging.error("承認待ち終了。手動で再実行してください")
                    if not self.pair:
                        await asyncio.Event().wait()
                    return 1
                await asyncio.sleep(min(300, self.delay * random.uniform(0.8, 1.2)))
                self.delay = min(300, self.delay * 2)
                self.metrics.reconnects.inc()
